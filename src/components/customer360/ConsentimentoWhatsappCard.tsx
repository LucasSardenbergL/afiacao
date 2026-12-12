// Consentimento WhatsApp do cliente (fonte ÚNICA: `whatsapp_consentimentos`, migration 20261212090435).
// Sem consentimento vigente = zero envio iniciado pela empresa (status do pedido e ofertas). A escrita é
// só pelas RPCs de staff — o banco força quem registrou/revogou (auth.uid() REAL; na lente "Ver como" o
// guard de RPC já bloqueia e aqui os botões ficam desabilitados). Revogar carimba; nada é apagado.
import { useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { MessageCircle, Plus } from 'lucide-react';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { track } from '@/lib/analytics';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import {
  Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle,
} from '@/components/ui/dialog';
import {
  Select, SelectContent, SelectItem, SelectTrigger, SelectValue,
} from '@/components/ui/select';
import {
  CANAIS_CAPTURA, FINALIDADES, chaveTelefone, formatarTelefone, mensagemDeErroConsentimento,
  montarEvidencia, referenciaSuficiente, rotuloFinalidade, type FinalidadeConsentimento,
} from './consentimento-whatsapp';

export interface ConsentimentoLinha {
  id: string;
  finalidade: string;
  telefone: string;
  evidencia: string;
  aceito_em: string;
  origem: string;
  created_at: string;
  revogado_em: string | null;
  revogacao_origem: string | null;
  revogacao_motivo: string | null;
}

const COLUNAS =
  'id, finalidade, telefone, evidencia, aceito_em, origem, created_at, revogado_em, revogacao_origem, revogacao_motivo';

const dataBr = (iso: string) => new Date(iso).toLocaleDateString('pt-BR');
const pad = (n: number) => String(n).padStart(2, '0');
// Horário de Brasília (UTC−3, sem horário de verão desde 2019), FIXO: a ficha é lida no fuso em que
// foi emitida, não no do navegador de quem digita (Codex r3 P0: Manaus deslocava 1h e mudava o lado
// do aceite em relação a um PARAR).
const BRASILIA_MS = 3 * 60 * 60 * 1000;
const agoraBrasilia = () => {
  const d = new Date(Date.now() - BRASILIA_MS);
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}T${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}`;
};
/**
 * Instante COMPROVADO do aceite (data e hora da ficha/mensagem), digitado pelo atendente. Nunca
 * inventa hora (Codex P0: "hoje ⇒ agora" transformava uma ficha das 9h, digitada depois de um PARAR
 * às 10h, num aceite posterior que reativava o envio). Futuro ou malformado ⇒ null.
 */
export function aceitoEmIso(dataHora: string, agora: Date = new Date()): string | null {
  const m = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})$/.exec(dataHora);
  if (!m) return null;
  const [, a, mes, d, h, min] = m.map(Number);
  const dia = new Date(Date.UTC(a, mes - 1, d));
  if (dia.getUTCMonth() !== mes - 1 || dia.getUTCDate() !== d || h > 23 || min > 59) return null;
  const t = Date.UTC(a, mes - 1, d, h, min) + BRASILIA_MS;
  if (t > agora.getTime()) return null;
  return new Date(t).toISOString();
}

// O PostHog anexa a URL a todo evento; aqui ela traz o id do cliente. O sensor vai com a rota canônica.
const ROTA_CANONICA = { $current_url: '/admin/customers/:customerId/360', $pathname: '/admin/customers/:customerId/360' };

const ORIGEM_REVOGACAO: Record<string, string> = {
  staff: 'revogado pela equipe',
  substituicao: 'substituído por outro telefone',
  inbound_parar: 'cliente pediu PARAR no WhatsApp',
};

export function ConsentimentoWhatsappCard({
  customerId,
  telefoneCadastro,
}: {
  customerId: string;
  telefoneCadastro: string | null;
}) {
  const { isImpersonating } = useImpersonation();
  const qc = useQueryClient();
  const chaveQuery = ['c360-consentimento-whatsapp', customerId];

  // Vigentes à parte e SEM teto (são poucos por desenho: 1 status + 1 por telefone com ofertas); o
  // histórico é que tem teto. Assim nenhum vigente antigo some atrás do limite do histórico.
  const leitura = useQuery({
    queryKey: [...chaveQuery, 'vigentes'],
    staleTime: 60_000,
    queryFn: async (): Promise<ConsentimentoLinha[]> => {
      const { data, error } = await supabase
        .from('whatsapp_consentimentos')
        .select(COLUNAS)
        .eq('customer_user_id', customerId)
        .is('revogado_em', null)
        .order('created_at', { ascending: false });
      if (error) throw error;
      return (data ?? []) as ConsentimentoLinha[];
    },
  });
  const leituraHistorico = useQuery({
    queryKey: [...chaveQuery, 'historico'],
    staleTime: 60_000,
    queryFn: async (): Promise<ConsentimentoLinha[]> => {
      const { data, error } = await supabase
        .from('whatsapp_consentimentos')
        .select(COLUNAS)
        .eq('customer_user_id', customerId)
        .not('revogado_em', 'is', null)
        .order('revogado_em', { ascending: false })
        .limit(50);
      if (error) throw error;
      return (data ?? []) as ConsentimentoLinha[];
    },
  });

  const [abrirRegistro, setAbrirRegistro] = useState(false);
  const [abrirParada, setAbrirParada] = useState(false);
  const [revogando, setRevogando] = useState<ConsentimentoLinha | null>(null);

  const vigentes = leitura.data ?? [];
  const historico = leituraHistorico.data ?? [];
  // Ausência só se afirma com leitura COMPLETA e sem erro — refetch que falhou com cache em mãos
  // (isError + data) não pode dizer "nada sai".
  const leituraLimpa = leitura.isSuccess && !leitura.isError && !leitura.isFetching;

  return (
    <Card data-testid="c360-consentimento-whatsapp">
      <CardHeader className="pb-3 flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-sm font-medium flex items-center gap-2">
          <MessageCircle className="w-4 h-4 text-muted-foreground" aria-hidden />
          Consentimento WhatsApp
        </CardTitle>
        <Button
          size="sm"
          variant="outline"
          className="gap-1.5"
          disabled={isImpersonating || leitura.isError || leitura.isLoading}
          onClick={() => setAbrirRegistro(true)}
        >
          <Plus className="w-3.5 h-3.5" aria-hidden />
          Registrar
        </Button>
      </CardHeader>
      <div className="px-6 -mt-2">
        {/* Pedido de parada mesmo sem nenhum registro (Codex r6): barra a ficha de aceite anterior
            que seja lançada depois. */}
        <Button
          size="sm"
          variant="link"
          className="h-auto p-0 text-xs"
          disabled={isImpersonating}
          onClick={() => setAbrirParada(true)}
        >
          Pedido de parada por telefone
        </Button>
      </div>
      <CardContent className="space-y-3 text-sm">
        {leitura.isLoading && <p className="text-xs text-muted-foreground">Carregando…</p>}
        {leitura.isError && (
          <p className="text-xs text-status-error" data-testid="c360-consentimento-falha">
            Não consegui ler os consentimentos. Sem essa leitura não dá para saber se o cliente autorizou.
          </p>
        )}
        {leituraLimpa && vigentes.length === 0 && (
          <p className="text-xs text-muted-foreground" data-testid="c360-consentimento-vazio">
            Nenhum consentimento vigente — o cliente não recebe avisos nem ofertas pelo WhatsApp.
          </p>
        )}
        {vigentes.map((c) => (
          <div key={c.id} className="flex items-start justify-between gap-3" data-testid="c360-consentimento-vigente">
            <div className="min-w-0 space-y-0.5">
              <div className="flex items-center gap-2">
                <Badge variant="secondary">{rotuloFinalidade(c.finalidade)}</Badge>
                <span className="font-medium tabular-nums">{formatarTelefone(c.telefone)}</span>
              </div>
              <p className="text-xs text-muted-foreground">
                Aceite em {dataBr(c.aceito_em)}
                {c.origem === 'inbound_palavra' ? ' · pelo WhatsApp' : ''} · {c.evidencia}
              </p>
            </div>
            <Button size="sm" variant="ghost" disabled={isImpersonating} onClick={() => setRevogando(c)}>
              Revogar
            </Button>
          </div>
        ))}
        {leituraHistorico.isError && (
          <p className="text-xs text-muted-foreground">Não consegui ler o histórico de revogações.</p>
        )}
        {historico.length > 0 && (
          <details className="text-xs text-muted-foreground">
            <summary className="cursor-pointer">Histórico ({historico.length})</summary>
            <ul className="mt-2 space-y-1">
              {historico.map((c) => (
                <li key={c.id} data-testid="c360-consentimento-revogado">
                  {rotuloFinalidade(c.finalidade)} · {formatarTelefone(c.telefone)} · aceite {dataBr(c.aceito_em)} ·{' '}
                  {ORIGEM_REVOGACAO[c.revogacao_origem ?? ''] ?? 'revogado'} em {dataBr(c.revogado_em as string)}
                  {c.revogacao_motivo ? ` (${c.revogacao_motivo})` : ''}{' '}
                  {/* Novo pedido de parada sem nada vigente (Codex r5): vira fato com a hora de agora e
                      barra uma ficha de aceite anterior que chegue atrasada. */}
                  <Button
                    size="sm"
                    variant="link"
                    className="h-auto p-0 text-xs"
                    disabled={isImpersonating}
                    onClick={() => setRevogando(c)}
                  >
                    Registrar pedido de parada
                  </Button>
                </li>
              ))}
            </ul>
          </details>
        )}
      </CardContent>

      {abrirRegistro && (
        <RegistrarDialog
          customerId={customerId}
          telefoneCadastro={telefoneCadastro}
          vigentes={vigentes}
          onFechar={() => setAbrirRegistro(false)}
          onSalvo={() => qc.invalidateQueries({ queryKey: chaveQuery })}
        />
      )}
      {abrirParada && (
        <ParadaDialog
          customerId={customerId}
          telefoneCadastro={telefoneCadastro}
          onFechar={() => setAbrirParada(false)}
          onSalvo={() => qc.invalidateQueries({ queryKey: chaveQuery })}
        />
      )}
      {revogando && (
        <RevogarDialog
          consentimento={revogando}
          onFechar={() => setRevogando(null)}
          onSalvo={() => qc.invalidateQueries({ queryKey: chaveQuery })}
        />
      )}
    </Card>
  );
}

function RegistrarDialog({
  customerId, telefoneCadastro, vigentes, onFechar, onSalvo,
}: {
  customerId: string;
  telefoneCadastro: string | null;
  vigentes: ConsentimentoLinha[];
  onFechar: () => void;
  onSalvo: () => void;
}) {
  const [finalidade, setFinalidade] = useState<FinalidadeConsentimento>('status_pedido');
  const [telefone, setTelefone] = useState(telefoneCadastro ?? '');
  const [canal, setCanal] = useState<string>(CANAIS_CAPTURA[0]);
  const [referencia, setReferencia] = useState('');
  const [dataHora, setDataHora] = useState('');

  const chave = chaveTelefone(telefone);
  const aceitoEm = aceitoEmIso(dataHora);
  const substitui = finalidade === 'status_pedido'
    ? vigentes.find((v) => v.finalidade === 'status_pedido' && chaveTelefone(v.telefone) !== chave)
    : undefined;
  const pronto = !!chave && !!aceitoEm && referenciaSuficiente(referencia);

  const salvar = useMutation({
    mutationFn: async () => {
      const { data, error } = await supabase.rpc('whatsapp_consentimento_registrar', {
        p_customer_user_id: customerId,
        p_finalidade: finalidade,
        p_telefone: telefone,
        p_evidencia: montarEvidencia(canal, referencia),
        p_aceito_em: aceitoEm as string,
      });
      if (error) throw error;
      return data;
    },
    onSuccess: () => {
      track('whatsapp.consentimento_registrado', { finalidade, substituiu: !!substitui, ...ROTA_CANONICA });
      toast.success('Consentimento registrado.');
      onSalvo();
      onFechar();
    },
    onError: (e: { code?: string; message?: string }) => {
      toast.error(mensagemDeErroConsentimento(e?.code, e?.message));
    },
  });

  return (
    <Dialog open onOpenChange={(o) => { if (!o) onFechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Registrar consentimento WhatsApp</DialogTitle>
          <DialogDescription>
            Só registre se o cliente autorizou de forma verificável. Sem isso, nada é enviado.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <div className="space-y-1">
            <Label htmlFor="cs-finalidade">Finalidade</Label>
            <Select value={finalidade} onValueChange={(v) => setFinalidade(v as FinalidadeConsentimento)}>
              <SelectTrigger id="cs-finalidade"><SelectValue /></SelectTrigger>
              <SelectContent>
                {FINALIDADES.map((f) => <SelectItem key={f.valor} value={f.valor}>{f.rotulo}</SelectItem>)}
              </SelectContent>
            </Select>
            <p className="text-xs text-muted-foreground">{FINALIDADES.find((f) => f.valor === finalidade)?.ajuda}</p>
          </div>
          <div className="space-y-1">
            <Label htmlFor="cs-telefone">Telefone autorizado (com DDD)</Label>
            <Input id="cs-telefone" value={telefone} onChange={(e) => setTelefone(e.target.value)} inputMode="tel" />
            {telefone.trim() !== '' && !chave && (
              <p className="text-xs text-status-error" data-testid="cs-telefone-invalido">
                Número inválido: use DDD + número brasileiro completo (celular com o 9).
              </p>
            )}
            {substitui && (
              <p className="text-xs text-status-warning" data-testid="cs-substitui">
                Substitui o telefone atual de status do pedido ({formatarTelefone(substitui.telefone)}).
              </p>
            )}
          </div>
          <div className="space-y-1">
            <Label htmlFor="cs-canal">Como o cliente autorizou</Label>
            <Select value={canal} onValueChange={setCanal}>
              <SelectTrigger id="cs-canal"><SelectValue /></SelectTrigger>
              <SelectContent>
                {CANAIS_CAPTURA.map((c) => <SelectItem key={c} value={c}>{c}</SelectItem>)}
              </SelectContent>
            </Select>
          </div>
          <div className="space-y-1">
            <Label htmlFor="cs-referencia">Referência verificável</Label>
            <Input
              id="cs-referencia"
              value={referencia}
              onChange={(e) => setReferencia(e.target.value)}
              placeholder="ex.: ficha nº 1234 arquivada na loja"
            />
          </div>
          <div className="space-y-1">
            <Label htmlFor="cs-quando">Data e hora do aceite (horário de Brasília, como na ficha/mensagem)</Label>
            <Input
              id="cs-quando"
              type="datetime-local"
              value={dataHora}
              max={agoraBrasilia()}
              onChange={(e) => setDataHora(e.target.value)}
            />
            <p className="text-xs text-muted-foreground">
              Use o instante em que o cliente autorizou, não o de agora. Um aceite anterior a um pedido de PARAR não reativa o envio.
            </p>
          </div>
        </div>
        <DialogFooter>
          <Button variant="outline" onClick={onFechar}>Cancelar</Button>
          <Button disabled={!pronto || salvar.isPending} onClick={() => salvar.mutate()}>
            {salvar.isPending ? 'Salvando…' : 'Registrar'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function RevogarDialog({
  consentimento, onFechar, onSalvo,
}: {
  consentimento: ConsentimentoLinha;
  onFechar: () => void;
  onSalvo: () => void;
}) {
  const [motivo, setMotivo] = useState('');
  const novoPedido = consentimento.revogado_em != null;
  const revogar = useMutation({
    mutationFn: async () => {
      const { data, error } = await supabase.rpc('whatsapp_consentimento_revogar', {
        p_consentimento_id: consentimento.id,
        p_motivo: motivo,
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (revogouAgora) => {
      track('whatsapp.consentimento_revogado', {
        finalidade: consentimento.finalidade,
        ja_estava_revogado: revogouAgora === false,
        ...ROTA_CANONICA,
      });
      toast.success(revogouAgora === false ? 'Pedido de parada registrado (nada estava vigente para este telefone).' : 'Consentimento revogado.');
      onSalvo();
      onFechar();
    },
    onError: (e: { code?: string; message?: string }) => {
      toast.error(mensagemDeErroConsentimento(e?.code, e?.message));
    },
  });

  return (
    <Dialog open onOpenChange={(o) => { if (!o) onFechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{novoPedido ? 'Registrar novo pedido de parada' : 'Revogar consentimento'}</DialogTitle>
          <DialogDescription>
            {rotuloFinalidade(consentimento.finalidade)} · {formatarTelefone(consentimento.telefone)}.{' '}
            {novoPedido
              ? 'O pedido vale a partir de agora: nenhum aceite anterior, mesmo registrado depois, reativa o envio.'
              : 'O registro fica no histórico; o envio para esse telefone para.'}
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-1">
          <Label htmlFor="cs-motivo">Motivo</Label>
          <Textarea id="cs-motivo" value={motivo} onChange={(e) => setMotivo(e.target.value)} placeholder="ex.: cliente pediu por telefone" />
        </div>
        <DialogFooter>
          <Button variant="outline" onClick={onFechar}>Cancelar</Button>
          <Button
            variant="destructive"
            disabled={motivo.trim().length < 5 || revogar.isPending}
            onClick={() => revogar.mutate()}
          >
            {revogar.isPending ? 'Registrando…' : novoPedido ? 'Registrar pedido' : 'Revogar'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

function ParadaDialog({
  customerId, telefoneCadastro, onFechar, onSalvo,
}: {
  customerId: string;
  telefoneCadastro: string | null;
  onFechar: () => void;
  onSalvo: () => void;
}) {
  const [finalidade, setFinalidade] = useState<FinalidadeConsentimento>('ofertas');
  const [telefone, setTelefone] = useState(telefoneCadastro ?? '');
  const [motivo, setMotivo] = useState('');
  const chave = chaveTelefone(telefone);
  const parar = useMutation({
    mutationFn: async () => {
      const { data, error } = await supabase.rpc('whatsapp_consentimento_registrar_parada', {
        p_customer_user_id: customerId,
        p_finalidade: finalidade,
        p_telefone: telefone,
        p_motivo: motivo,
      });
      if (error) throw error;
      return data;
    },
    onSuccess: (calou) => {
      track('whatsapp.consentimento_revogado', {
        finalidade,
        ja_estava_revogado: calou === false,
        sem_registro: true,
        ...ROTA_CANONICA,
      });
      toast.success(calou === false ? 'Pedido de parada registrado (nada estava vigente para este telefone).' : 'Pedido de parada registrado e envio interrompido.');
      onSalvo();
      onFechar();
    },
    onError: (e: { code?: string; message?: string }) => {
      toast.error(mensagemDeErroConsentimento(e?.code, e?.message));
    },
  });

  return (
    <Dialog open onOpenChange={(o) => { if (!o) onFechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Registrar pedido de parada</DialogTitle>
          <DialogDescription>
            Vale a partir de agora para este telefone: nenhum aceite anterior, mesmo lançado depois, reativa o envio.
          </DialogDescription>
        </DialogHeader>
        <div className="space-y-3">
          <div className="space-y-1">
            <Label htmlFor="cp-finalidade">Finalidade</Label>
            <Select value={finalidade} onValueChange={(v) => setFinalidade(v as FinalidadeConsentimento)}>
              <SelectTrigger id="cp-finalidade"><SelectValue /></SelectTrigger>
              <SelectContent>
                {FINALIDADES.map((f) => <SelectItem key={f.valor} value={f.valor}>{f.rotulo}</SelectItem>)}
              </SelectContent>
            </Select>
          </div>
          <div className="space-y-1">
            <Label htmlFor="cp-telefone">Telefone (com DDD)</Label>
            <Input id="cp-telefone" value={telefone} onChange={(e) => setTelefone(e.target.value)} inputMode="tel" />
            {telefone.trim() !== '' && !chave && (
              <p className="text-xs text-status-error">Número inválido: use DDD + número brasileiro completo.</p>
            )}
          </div>
          <div className="space-y-1">
            <Label htmlFor="cp-motivo">Motivo do pedido</Label>
            <Textarea id="cp-motivo" value={motivo} onChange={(e) => setMotivo(e.target.value)} placeholder="ex.: cliente pediu no balcão" />
          </div>
        </div>
        <DialogFooter>
          <Button variant="outline" onClick={onFechar}>Cancelar</Button>
          <Button
            variant="destructive"
            disabled={!chave || motivo.trim().length < 5 || parar.isPending}
            onClick={() => parar.mutate()}
          >
            {parar.isPending ? 'Registrando…' : 'Registrar pedido'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
