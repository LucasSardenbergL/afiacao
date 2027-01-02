import { useState } from 'react';
import { MessageSquareText, ChevronDown, ChevronUp, Loader2, Lock, Send, CheckCircle2 } from 'lucide-react';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { useAuth } from '@/contexts/AuthContext';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { useRouteContactList } from '@/queries/useRouteContactList';
import type { RouteContactItem } from '@/queries/useRouteContactList';
import { usePropostaPreview } from '@/queries/usePropostaPreview';
import type { PropostaPreview } from '@/queries/usePropostaPreview';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { estadoDeLeitura, naoConsegui, type EstadoSemLeitura } from '@/lib/leitura/estado-de-leitura';
import { EmptyState } from '@/components/EmptyState';
import { Card } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import {
  avaliarCotacaoProposta,
  nomeParaSaudacao,
  formatarPrazoEntrega,
  type CotacaoProposta,
  lerCotacao,
  type MotivoTravaLinha,
  type MotivoTravaGeral,
} from '@/lib/whatsapp/proposta-cotacao';
import { waChaveTelefone } from '@/lib/whatsapp/inbound';
import { propostaRecente } from '@/lib/whatsapp/proposta-recente';
import { ResumoMotorRota } from '@/components/whatsapp/ResumoMotorRota';
import {
  dedupeKeyProposta, enviarProposta, envioConfirmado, orcamentoDaProposta, quantidadeCabeNoTexto, registrarJaEnviada, TEMPLATE_PROPOSTA,
} from '@/services/whatsappProposta';
import { likePrefixPattern } from '@/lib/postgrest';
import { comNulo } from '@/lib/rpc-args';
import { track } from '@/lib/analytics';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { hojeSP } from '@/lib/time/sp-day';
import { useHojeSP } from '@/lib/time/useHojeSP';
import { cn } from '@/lib/utils';

function fmtBRL(v: number): string { return v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' }); }

/** Idade máxima da revisão: depois disso a vendedora RECOTA (preço/estoque/prazo podem
 * ter mudado — "recotação no envio" não pode envelhecer indefinidamente; Codex P1). */
const TTL_REVISAO_MS = 10 * 60_000;

const MOTIVO_LINHA_LABEL: Record<MotivoTravaLinha, string> = {
  nao_encontrado: 'fora do catálogo da conta',
  inativo: 'SKU inativo',
  sem_unidade: 'sem unidade',
  sem_preco: 'sem preço válido',
  qtd_invalida: 'quantidade sugerida inválida',
  sem_estoque_info: 'estoque desconhecido',
  estoque_insuficiente: 'estoque insuficiente',
};
const MOTIVO_GERAL_LABEL: Record<MotivoTravaGeral, string> = {
  sem_prazo: 'sem data de entrega derivável da rota',
  sem_nome: 'cliente sem nome para o template',
  sem_telefone: 'cliente sem telefone',
  cesta_vazia: 'cesta vazia',
  template_indisponivel: 'template ilegível — sem a mensagem exata não há envio',
  template_inativo: 'template aguardando aprovação da Meta',
  mensagem_longa: 'mensagem acima do limite da Meta (1024) — reduza a cesta',
  conversa_de_outro_cliente: 'o telefone pertence à conversa de OUTRO cliente',
};

type PrazoEntrega = { iso: string; label: string } | null;

/** O que já aconteceu com a proposta DESTA rota. Não nulo = o botão de envio não volta (o toast some em segundos). */
interface Situacao {
  tipo: 'enviada' | 'sem_orcamento' | 'em_andamento' | 'incerta' | 'sem_registro';
  /** Texto que fica na tela; null = o botão já diz tudo. */
  aviso: string | null;
}
const BOTAO_POR_SITUACAO: Record<Situacao['tipo'], string> = {
  enviada: 'Enviada',
  sem_orcamento: 'Registrar orçamento',
  em_andamento: 'Em andamento',
  incerta: 'Sem confirmação',
  sem_registro: 'Enviada',
};

/** Snapshot IMUTÁVEL da revisão: o clique "Enviar" usa SÓ isto (nunca mistura com
 * dados que sofreram refetch depois do cotar — Codex P1 "payload híbrido"). */
interface Revisao {
  cotacao: CotacaoProposta;
  cotadaEm: number;
  dia: string; // dia de SP em que o prazo ("amanhã (dd/mm)") foi calculado — virou, a revisão não vale
  /** Proposta de OUTRA rota que este cliente recebeu dentro da cadência: avisa, não trava. */
  recente: ReturnType<typeof propostaRecente>;
  /** Lida do banco: sobrevive a recarregar e vale para outra aba e outra vendedora. */
  situacao: Situacao | null;
  /** SKUs cuja quantidade a mensagem arredondaria: travam a proposta inteira, como no motor. */
  qtdNaoCabe: ReadonlySet<number>;
  envio: {
    customerUserId: string;
    account: string;
    phoneE164: string;
    primeiroNome: string;
    documento: string | null;
    prazo: { iso: string; label: string };
  } | null; // null quando travada (não há envio possível)
}

/** O envio já gravado com a chave desta rota → o que a tela mostra. Recusa provada (retry_seguro) não conta: pode enviar. */
async function situacaoDoEnvio(
  envio: { status: string; retry_seguro: boolean | null; created_at: string } | undefined, chave: string,
): Promise<Situacao | null> {
  if (!envio || (envio.status === 'failed' && envio.retry_seguro === true)) return null;
  if (envio.status === 'queued') return { tipo: 'em_andamento', aviso: EM_ANDAMENTO };
  // 'failed' sem prova, ou status que esta tela não conhece: na dúvida, pode ter saído
  if (!envioConfirmado(envio.status)) return { tipo: 'incerta', aviso: INCERTA_NESTA_ROTA };
  const quando = fmtDiaMes(envio.created_at);
  return (await orcamentoDaProposta(supabase, chave))
    ? { tipo: 'enviada', aviso: `A proposta desta rota já foi enviada em ${quando}.` }
    : { tipo: 'sem_orcamento', aviso: `A proposta desta rota já foi enviada em ${quando}, mas não encontrei o orçamento dela. Registrar não manda outra mensagem, e só grava se os itens abaixo forem os que o cliente recebeu.` };
}

/** Recotação no CLIQUE (money-path): RPC determinística + travas puras + render fiel. */
async function cotarProposta(
  preview: PropostaPreview,
  cliente: RouteContactItem,
  prazo: PrazoEntrega,
  dia: string,
): Promise<Revisao> {
  const enviaveis = [...preview.cesta.principal, ...preview.cesta.secundarios.slice(0, 3)];
  const skus = [...new Set([
    ...enviaveis.map(i => i.omie_codigo_produto),
    ...preview.crossSell.map(c => c.omie_codigo_produto),
  ])];
  // a MESMA chave da edge e da tabela única (waChaveTelefone): '0055 …' não pode divergir do banco (Codex r6 P0-1)
  const phoneKey = waChaveTelefone(cliente.phone);
  const padraoEnvios = likePrefixPattern(dedupeKeyProposta(cliente.customerUserId, ''));
  if (!padraoEnvios) throw new Error('cliente sem identificador');
  const [cotRes, tplRes, convRes, enviosRes] = await Promise.all([
    // `p_account` NULL não casa linha nenhuma → cotação vazia → o avaliador TRAVA (fail-closed, como antes).
    supabase.rpc(
      'get_whatsapp_proposta_cotacao',
      comNulo<'get_whatsapp_proposta_cotacao', 'p_account'>({
        p_customer_user_id: cliente.customerUserId,
        p_account: preview.account,
        p_skus: skus,
      }),
    ),
    supabase.from('whatsapp_templates').select('corpo_referencia, ativo').eq('nome', TEMPLATE_PROPOSTA).maybeSingle(),
    // o elo não pode apontar conversa de OUTRO cliente (telefone compartilhado/reutilizado)
    phoneKey
      ? supabase.from('whatsapp_conversations').select('customer_user_id').eq('phone_key', phoneKey).maybeSingle()
      : Promise.resolve({ data: null, error: null }),
    supabase.from('whatsapp_template_sends').select('dedupe_key, status, retry_seguro, created_at, reservado_em')
      .like('dedupe_key', padraoEnvios),
  ]);
  if (cotRes.error) throw new Error(cotRes.error.message);
  // Falha na leitura do elo NÃO pode degradar para "sem conversa": `donoConversa=null`
  // apaga a trava `conversa_de_outro_cliente` e a proposta (com preços) sairia no fio de
  // OUTRO cliente. Erro ≠ ausência — mesmo tratamento da cotação acima (fail-closed).
  if (convRes.error) throw new Error(convRes.error.message);
  // sem ler os envios anteriores, a tela não pode dar a entender que não houve nenhum
  if (enviosRes.error) throw new Error(enviosRes.error.message);

  // template ilegível (erro OU ausente) → template:null → o avaliador TRAVA (Codex P1)
  const tpl = !tplRes.error && tplRes.data
    ? { corpoReferencia: (tplRes.data as { corpo_referencia: string }).corpo_referencia, ativo: (tplRes.data as { ativo: boolean }).ativo }
    : null;

  const donoConversa = (convRes.data as { customer_user_id: string | null } | null)?.customer_user_id ?? null;
  const travasExtras: MotivoTravaGeral[] =
    donoConversa && donoConversa !== cliente.customerUserId ? ['conversa_de_outro_cliente'] : [];

  const primeiroNome = nomeParaSaudacao(preview.nomeCliente);
  const cotacao = avaliarCotacaoProposta({
    cesta: preview.cesta,
    maxSecundarios: 3,
    crossSell: preview.crossSell,
    cotacao: lerCotacao(cotRes.data ?? []),
    nomesPorSku: preview.nomesPorSku,
    prazoEntrega: prazo,
    primeiroNome,
    telefone: cliente.phone,
    template: tpl,
    travasExtras,
  });

  const envio = !cotacao.travada && prazo && primeiroNome && cliente.phone && preview.account
    ? {
        customerUserId: cliente.customerUserId,
        account: preview.account,
        phoneE164: cliente.phone,
        primeiroNome,
        documento: preview.documentoCliente,
        prazo,
      }
    : null;

  const chaveDaRota = prazo ? dedupeKeyProposta(cliente.customerUserId, prazo.iso) : '';
  const recente = propostaRecente(enviosRes.data ?? [], chaveDaRota, Date.now());
  const situacao = await situacaoDoEnvio((enviosRes.data ?? []).find(e => e.dedupe_key === chaveDaRota), chaveDaRota);
  const qtdNaoCabe = new Set(cotacao.linhas.filter(l => !l.motivoTrava && !quantidadeCabeNoTexto(l.qtd)).map(l => l.omie_codigo_produto));

  return { cotacao, cotadaEm: Date.now(), dia, recente, situacao, qtdNaoCabe, envio: qtdNaoCabe.size > 0 ? null : envio };
}

const fmtDiaMes = (iso: string) =>
  new Date(iso).toLocaleDateString('pt-BR', { day: '2-digit', month: '2-digit', timeZone: 'America/Sao_Paulo' });

function PainelRevisao({ rev, onEnviar, enviando, situacao, naLente }: {
  rev: Revisao;
  onEnviar: () => void;
  enviando: boolean;
  situacao: Situacao | null;
  naLente: boolean;
}) {
  const { cotacao, recente, qtdNaoCabe } = rev;
  const travada = cotacao.travada || qtdNaoCabe.size > 0;
  const bloqueada = situacao !== null && situacao.tipo !== 'sem_orcamento';
  return (
    <div className="mt-3 space-y-2 border rounded-md p-3 bg-muted/20">
      <div className="text-xs font-medium">Recotação Omie (agora)</div>

      {recente && (
        <div className="text-xs text-status-warning">
          {recente.incerta
            ? `Há uma proposta em ${fmtDiaMes(recente.em)} sem confirmação de envio — confira no WhatsApp do cliente antes de mandar outra.`
            : `Este cliente já recebeu uma proposta em ${fmtDiaMes(recente.em)}, de outra rota — confira se vale mandar outra agora.`}
        </div>
      )}

      {cotacao.travasGerais.length > 0 && (
        <div className="text-xs text-status-error">
          {cotacao.travasGerais.map(m => MOTIVO_GERAL_LABEL[m]).join(' · ')}
        </div>
      )}

      <div className="space-y-1">
        {cotacao.linhas.map(l => (
          <div key={l.omie_codigo_produto} className="flex items-center gap-2 text-xs">
            <span className="flex-1 min-w-0 truncate">{l.qtd}× {l.nome}</span>
            {l.motivoTrava || qtdNaoCabe.has(l.omie_codigo_produto) ? (
              <Badge variant="destructive" className="shrink-0">
                {l.motivoTrava ? MOTIVO_LINHA_LABEL[l.motivoTrava] : `quantidade ${l.qtd.toLocaleString('pt-BR', { maximumFractionDigits: 6 })} não cabe na mensagem`}
              </Badge>
            ) : (
              <>
                <span className="font-tabular shrink-0">{fmtBRL((l.preco as number) * l.qtd)}</span>
                <span className="text-muted-foreground shrink-0">({fmtBRL(l.preco as number)}/{l.unidade} · {l.fonte})</span>
              </>
            )}
          </div>
        ))}
      </div>

      {cotacao.crossSellRemovidos.length > 0 && (
        <div className="text-[11px] text-muted-foreground">
          sugestão removida (indisponível): {cotacao.crossSellRemovidos.map(x => x.nome).join(', ')}
        </div>
      )}

      {cotacao.total !== null && (
        <div className="flex items-center justify-between text-sm border-t pt-2">
          <span>Total da proposta</span>
          <span className="kpi-value">{fmtBRL(cotacao.total)}</span>
        </div>
      )}

      {cotacao.render && (
        <div>
          <div className="text-[11px] text-muted-foreground mb-1">Mensagem exata (template Meta):</div>
          <pre className="whitespace-pre-wrap text-xs bg-background border rounded-md p-2 font-sans">{cotacao.render}</pre>
        </div>
      )}

      <div className="flex items-center gap-2 pt-1">
        <Button size="sm" onClick={onEnviar} disabled={travada || enviando || bloqueada || naLente}>
          {enviando ? <Loader2 className="w-4 h-4 animate-spin" /> : travada ? <Lock className="w-4 h-4" /> : <Send className="w-4 h-4" />}
          {bloqueada ? BOTAO_POR_SITUACAO[situacao.tipo] : travada ? 'Travada' : situacao ? BOTAO_POR_SITUACAO[situacao.tipo] : 'Enviar via WhatsApp'}
        </Button>
        {travada && (
          <span className="text-[11px] text-muted-foreground">proposta não sai parcial — resolva as travas acima</span>
        )}
      </div>
    </div>
  );
}

const AVISO_DIA_VELHO = 'O dia virou e esta tela ainda está no dia anterior — ela se atualiza em até 1 minuto. Se não mudar, recarregue a página.';
const EM_ANDAMENTO = 'Outro envio desta proposta está em andamento — aguarde alguns segundos e recote. Se continuar assim, avise a gestão.';
const INCERTA_NESTA_ROTA = 'Envio sem confirmação: a proposta desta rota já foi tentada e pode ter saído — confira no WhatsApp do cliente e avise a gestão';

function PropostaRow({ cliente, prazo, dia }: { cliente: RouteContactItem; prazo: PrazoEntrega; dia: string }) {
  const [aberto, setAberto] = useState(false);
  const { data, isLoading, status, fetchStatus, refetch } = usePropostaPreview(cliente.customerUserId, { enabled: aberto });
  // Falha (ou sem rede) não pode deixar o card aberto e em BRANCO — indistinguível de "nada a propor".
  const estadoPreview = estadoDeLeitura({ status, fetchStatus });
  const { user } = useAuth();
  const { isImpersonating } = useImpersonation();
  const [rev, setRev] = useState<Revisao | null>(null);
  const [cotando, setCotando] = useState(false);
  const [enviando, setEnviando] = useState(false);
  const [situacao, setSituacao] = useState<Situacao | null>(null);
  const enviada = situacao?.tipo === 'enviada';

  const cotar = async () => {
    // só sobre uma leitura PRONTA: com o refetch em falha, `data` é a cesta ANTIGA
    if (!data || estadoPreview !== 'pronta' || enviando) return;
    // a tela ainda não percebeu a virada (aparelho recém-acordado): cotar agora montaria a revisão com o prazo de ontem
    if (hojeSP() !== dia) {
      toast.warning(AVISO_DIA_VELHO);
      return;
    }
    setRev(null); // a revisão anterior não pode ser enviada enquanto esta é lida, nem se esta falhar
    setCotando(true);
    try {
      const r = await cotarProposta(data, cliente, prazo, dia);
      setRev(r.situacao?.tipo === 'enviada' ? null : r); // já enviada: esta cotação pode não ser a que o cliente recebeu
      // o banco manda, menos para apagar a dúvida (ou o envio) que ESTA tela viu e a leitura ainda não mostra
      setSituacao(atual => {
        const lido = r.situacao?.tipo;
        if ((atual?.tipo === 'incerta' || atual?.tipo === 'sem_orcamento') && lido !== 'enviada' && lido !== 'sem_orcamento') return atual;
        return r.situacao ?? (atual?.tipo === 'em_andamento' ? null : atual);
      });
      track('whatsapp.proposta_cotada', {
        travada: r.cotacao.travada || r.qtdNaoCabe.size > 0,
        linhas: r.cotacao.linhas.length,
        travas: [...r.cotacao.travasGerais, ...r.cotacao.linhas.filter(l => l.motivoTrava).map(l => l.motivoTrava), ...(r.qtdNaoCabe.size > 0 ? ['qtd_nao_cabe_no_texto'] : [])],
      });
    } catch (e) {
      toast.error('Recotação falhou: ' + (mensagemDeErro(e) ?? 'erro desconhecido'));
    } finally {
      setCotando(false);
    }
  };

  const enviar = async () => {
    if (!rev?.envio || !user || estadoPreview !== 'pronta' || cotando || isImpersonating) return;
    const soRegistrar = situacao?.tipo === 'sem_orcamento'; // a mensagem já saiu: só falta o orçamento
    // revisão envelheceu → recotar (preço/estoque/prazo podem ter mudado)
    if (Date.now() - rev.cotadaEm > TTL_REVISAO_MS) {
      setRev(null);
      toast.warning('A cotação expirou (mais de 10 min) — recote antes de enviar.');
      return;
    }
    // o dia de SP virou desde a cotação: "amanhã (22/12)" sairia no próprio dia 22 (o banco também recusa)
    if (hojeSP() !== rev.dia) {
      setRev(null);
      toast.warning('O dia virou desde a cotação — o prazo de entrega mudou. Recote antes de enviar.');
      return;
    }
    setEnviando(true);
    try {
      if (!soRegistrar) {
        // o dia pode ter sido cancelado (feriado, caminhão parado) com esta tela já aberta
        const { data: excecao, error: excecaoErr } = await supabase.from('route_calendar_override')
          .select('cancela_rota').eq('data', rev.envio.prazo.iso).maybeSingle();
        if (excecaoErr) throw new Error('não consegui conferir o calendário de entregas — tente de novo');
        if (excecao?.cancela_rota) {
          setRev(null);
          toast.warning(`Não há mais entrega ${rev.envio.prazo.label} — nada foi enviado. Recarregue a página.`);
          return;
        }
      }
      const r = await (soRegistrar ? registrarJaEnviada : enviarProposta)({
        supabase,
        customerUserId: rev.envio.customerUserId,
        account: rev.envio.account,
        phoneE164: rev.envio.phoneE164,
        primeiroNome: rev.envio.primeiroNome,
        prazo: rev.envio.prazo,
        cotacao: rev.cotacao,
        createdBy: user.id,
        customerDocument: rev.envio.documento,
      });
      if (r.ok) {
        setSituacao(r.orcamentoErro
          ? { tipo: 'sem_orcamento', aviso: `A proposta foi enviada, mas não confirmei o orçamento: ${r.orcamentoErro}` }
          : { tipo: 'enviada', aviso: r.jaEnviada ? 'A proposta desta rota já foi enviada, e o orçamento dela está registrado.' : null });
        // o orçamento pode ser o de outra aba: esta cotação não fica ao lado de "já enviada"
        if (r.jaEnviada && !r.orcamentoErro) setRev(null);
        if (!r.jaEnviada || !r.orcamentoErro) toast.success(r.jaEnviada ? 'Proposta já havia sido enviada para esta rota — registro conferido' : 'Proposta enviada ✓');
        if (r.orcamentoErro) toast.error('Orçamento não confirmado: ' + r.orcamentoErro);
        track('whatsapp.proposta_enviada', { jaEnviada: r.jaEnviada, comOrcamento: !!r.orcamentoId });
      } else if (r.motivo === 'envio_em_andamento' || r.motivo === 'ja_enviada_sem_registro') {
        setSituacao({ tipo: r.motivo === 'envio_em_andamento' ? 'em_andamento' : 'sem_registro', aviso: r.detalhe });
        toast.warning(r.detalhe);
      } else if (r.motivo === 'incerto') {
        setSituacao({ tipo: 'incerta', aviso: 'Envio sem confirmação: ' + r.detalhe });
        toast.warning('Envio sem confirmação: ' + r.detalhe); // pode ter saído: nunca "recusado"
      } else {
        toast.error(r.motivo === 'travada' ? 'Proposta travada: ' + r.detalhe : 'Envio recusado: ' + r.detalhe);
      }
    } catch (e) {
      // inclui o write-guard da lente "Ver como" (rejeição vira aviso, não unhandled)
      toast.error((soRegistrar ? 'Orçamento não confirmado: ' : 'Envio não realizado: ') + (mensagemDeErro(e) ?? 'erro desconhecido'));
    } finally {
      setEnviando(false);
    }
  };

  return (
    <Card className="p-3">
      <button type="button" onClick={() => setAberto(a => !a)} className="flex items-center gap-2 w-full text-left">
        <div className="flex-1 min-w-0">
          <div className="text-sm truncate">{cliente.name}</div>
          <div className="text-xs text-muted-foreground font-tabular">{cliente.cityKey.city}</div>
        </div>
        {enviada && <CheckCircle2 className="w-4 h-4 text-status-success shrink-0" />}
        <span className="kpi-value text-sm w-24 text-right">R$ {Math.round(cliente.valorDaLigacao)}</span>
        {aberto ? <ChevronUp className="w-4 h-4" /> : <ChevronDown className="w-4 h-4" />}
      </button>

      {aberto && (
        <div className="mt-3 border-t pt-3">
          {isLoading && <div className="text-xs text-muted-foreground">Gerando proposta…</div>}
          {naoConsegui(estadoPreview) && (
            <div>
              <AvisoLeituraFalhou oque="o histórico de compras deste cliente — nenhuma proposta foi montada" estado={estadoPreview} />
              <Button variant="outline" size="sm" onClick={() => refetch()}>Tentar de novo</Button>
            </div>
          )}
          {/* Só com a leitura PRONTA: se o refetch falha, o React Query mantém `data` (a cesta antiga) —
              mostrá-la sob o aviso "nenhuma proposta foi montada" seria contradição, e o "Cotar" a recotaria. */}
          {estadoPreview === 'pronta' && data && (
            data.proposta.vazia ? (
              <div className="text-xs text-muted-foreground">
                {data.semHistorico ? 'Sem histórico de pedidos recentes.' : 'Sem cesta de recompra confiável (histórico fino ou só SKUs inativos).'}
              </div>
            ) : (
              <>
                <pre className="whitespace-pre-wrap text-sm bg-muted/40 rounded-md p-3 font-sans">{data.proposta.texto}</pre>
                <div className="flex flex-wrap gap-2 mt-2 text-[11px] text-muted-foreground">
                  <Badge variant="secondary">{data.proposta.itensPrincipais} itens principais</Badge>
                  {data.crossSellCount > 0 && <Badge variant="outline">+{data.crossSellCount} cross-sell</Badge>}
                  {data.removidosInativos > 0 && <Badge variant="outline">{data.removidosInativos} SKU inativo oculto</Badge>}
                  <span>conta: {data.account}</span>
                  <span>· {data.totalPedidos} pedidos</span>
                </div>
                {data.statusesVistos.length > 0 && (
                  <div className="text-[11px] text-muted-foreground mt-1">status no histórico: {data.statusesVistos.join(', ')}</div>
                )}

                <div className="mt-3 flex items-center gap-2">
                  <Button size="sm" variant="secondary" onClick={cotar} disabled={cotando || enviando || enviada || !cliente.phone || isImpersonating}>
                    {cotando ? <Loader2 className="w-4 h-4 animate-spin" /> : <MessageSquareText className="w-4 h-4" />}
                    Cotar & revisar envio
                  </Button>
                  {!cliente.phone && <span className="text-[11px] text-status-warning">cliente sem telefone — envio indisponível</span>}
                  {isImpersonating && <span className="text-[11px] text-muted-foreground">indisponível na lente "Ver como"</span>}
                </div>
                {situacao?.aviso && (
                  <div role="status" className={cn('mt-2 text-xs', enviada ? 'text-muted-foreground' : 'text-status-warning')}>{situacao.aviso}</div>
                )}
                {rev && <PainelRevisao rev={rev} onEnviar={enviar} enviando={enviando} situacao={situacao} naLente={isImpersonating} />}
              </>
            )
          )}
        </div>
      )}
    </Card>
  );
}

export default function RotaPropostas() {
  // acompanha a virada: a aba aberta de um dia para o outro não segue na rota (nem no "amanhã") de ontem
  const workday = useHojeSP();
  const { data, status, fetchStatus, isFetching, refetch } = useRouteContactList(workday, { pararSemEntrega: true });
  const estado = estadoDeLeitura({ status, fetchStatus });

  if (estado === 'carregando') return <PageSkeleton variant="list" />;
  // Falha ou falta de rede NÃO vira "Nenhum cliente na fila" (§7 money-path). Sem o registro das ligações a fila traria
  // de volta quem já comprou nesta rota ou pediu para não ser contatado: na tela de ligações isso é aviso, aqui suspende.
  const semLigacoes = estado === 'pronta' && data?.cadenciaIndisponivel === true;
  const falha: EstadoSemLeitura | null = naoConsegui(estado) ? estado : semLigacoes ? 'erro' : null;
  if (falha) {
    return (
      <div className="p-4 space-y-3">
        <AvisoLeituraFalhou
          testId="aviso-fila-propostas"
          oque={semLigacoes ? 'o registro das ligações — as propostas ficam suspensas até ele voltar' : 'a fila de propostas'}
          estado={falha}
        />
        <Button variant="outline" size="sm" onClick={() => refetch()} disabled={isFetching}>Tentar de novo</Button>
      </div>
    );
  }

  // Dia cancelado ou fim de semana: a proposta promete entrega "amanhã", e nem a diária entrega.
  const semEntrega = data?.semEntregaAmanha === true;
  const fila = semEntrega ? [] : data?.whatsappQueue ?? [];
  const cidadesLabel = data?.cidades?.length ? data.cidades.join(', ') : null;
  const prazo = data && !semEntrega ? formatarPrazoEntrega(workday, data.routeDate, data.dailyOnly) : null;

  return (
    <div className="p-4 space-y-4">
      <header>
        <h1 className="font-display text-2xl">Propostas por WhatsApp</h1>
        <p className="text-sm text-muted-foreground">
          {semEntrega ? 'Sem entrega amanhã' : data?.dailyOnly ? 'Motor diário (Divinópolis + Carmo do Cajuru)' : cidadesLabel ? `Rota de amanhã — ${cidadesLabel}` : 'Sem rota para amanhã'}
          {prazo ? ` · entrega ${prazo.label}` : ''}
          {' · '}recotação Omie no envio — a vendedora decide enviar
        </p>
        <ResumoMotorRota />
      </header>

      {fila.length === 0 ? (
        <EmptyState
          icon={MessageSquareText}
          tone="operational"
          title={semEntrega ? 'Propostas pausadas: amanhã não há entrega' : 'Nenhum cliente na fila de WhatsApp'}
          description={semEntrega
            ? 'Toda proposta promete entrega para o dia seguinte. A fila volta quando houver entrega no dia seguinte.'
            : 'A fila de proposta (accept-a-proposal) vem dos clientes com recompra previsível nas cidades de amanhã.'}
        />
      ) : (
        <div className="space-y-2">
          {fila.map(c => <PropostaRow key={`${workday}:${c.customerUserId}`} cliente={c} prazo={prazo} dia={workday} />)}
        </div>
      )}
    </div>
  );
}
