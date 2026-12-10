# Modelos de desenvolvimento — roteamento por porta (política)

> Quais modelos o trabalho **assistido** usa e QUANDO — **política durável**, versionada.
> É sobre ferramentas de **desenvolvimento** (Opus/Claude Code, GLM, Codex, Gemini,
> DeepSeek), **não** o LLM que roda no produto/edge (esse está em `CLAUDE.md` §Convenções).
> Estado da máquina, auth, custos, comandos e credenciais vivem em
> `~/.config/afiacao/MODELOS-CHINESES.md` (local, fora do repo). Decisão em 2026-07-04.

## ⛔ Invariante (vale sempre)

- **Dado real bruto nunca entra em prompt de modelo externo (nenhum):** secrets,
  credenciais, tokens, `.env`, dump de banco, print/foto de cliente, número financeiro real.
- **Código, arquitetura, diff ou decisão sobre área sensível do Afiação core → Opus real**,
  com contexto sanitizado quando necessário. Decisão cara de errar → Opus.
- **GLM/Z.ai e DeepSeek nunca tocam o Afiação core** (nem código, nem dado).
- **Codex/Gemini** (reviewer/scout) só entram em contexto sensível com **diff/contexto
  sanitizado e sob demanda** — não recebem dado real cru.

**Área sensível do Afiação core** = money-path, cliente, financeiro, auth, RLS, billing,
migrations, Supabase, estoque, reposição, vendas, sync Omie, segurança, contratos públicos
de API.

## Portas

| Porta | Papel | Regra |
|---|---|---|
| **Opus real** | porta crítica do Afiação core | usar para código/arquitetura/diff de área sensível, money-path e decisão cara de errar; dado real bruto nunca entra em prompt |
| **GLM/Z.ai** | executor barato de volume não-sensível | usar **somente** em repo/worktree neutro |
| **Codex** | reviewer independente de diff | read-only, sob demanda, diff sanitizado |
| **Gemini** | scout / contexto / multimodal | triagem e contexto, **não** decisor final |
| **DeepSeek** | fallback barato | fora da rota default; nunca Afiação core nem dado real |

## Matriz de roteamento (por gatilho)

| Gatilho | Porta | Como |
|---|---|---|
| Crítico / alto risco / código, arquitetura ou diff de área sensível | **Opus real** | Claude Code, porta padrão; sanitizar contexto quando necessário |
| Volume NÃO-sensível: boilerplate, refactor mecânico, docs, protótipo, lib pura, teste sintético, auditoria sem dado real | **GLM** | `claude-glm` em repo/worktree **neutro** |
| Review independente de diff/PR (bug, regressão, edge case, teste faltante, simplificação) | **Codex** | `/codex review` (read-only, sob demanda) |
| Scout: mapear repo, contexto grande, sumarizar, PDF/screenshot/spec visual | **Gemini** | `/triagem-3-modelos` (lente) ou `gemini -p` |
| 3 vozes num alvo de risco, quando houver contexto sanitizado | Opus+Codex+Gemini | `/triagem-3-modelos` — sob demanda; se não der para sanitizar, usar só Opus |
| Review barato com Codex sem cota e tarefa genérica | DeepSeek | fallback; nunca Afiação core nem dado real |

Princípio: o gatilho primário é **qual PORTA você abre** (Opus vs GLM), decidido 1× por
sessão — não um roteador trocando no meio. Sem debate permanente.

## Confinamento — Opus vs GLM

**Decisão atual: GLM não roda no worktree principal do Afiação. O guardrail é confinamento
físico por repo/worktree neutro. Se essa decisão mudar, a Fase 1.5 vira obrigatória.**

- **Opus** é a porta padrão e a **única** para o Afiação core.
- **GLM** roda **isolado**: o wrapper `claude-glm` aponta endpoint/modelos só naquela
  invocação — não altera a config global; as demais sessões seguem Opus. Dentro de uma
  sessão GLM **tudo** é GLM (inclusive onde o harness "pediria Opus"). Decisão crítica ⇒
  sair e abrir sessão Opus.
- Nunca exportar o endpoint alternativo de forma global; `claude-glm` **fora do PATH**
  (chamar por caminho explícito).

## Riscos e mitigações

- **R1 — custo:** volume pesado em Opus é caro; GLM em repo neutro corta o volume
  periférico; o core segue Opus (aceito).
- **R2 — Codex troca de modelo sozinho:** automação promove o Codex ao melhor modelo do
  canal (é a cura do modelo descontinuado, não a doença). Mantida. Melhoria proposta:
  alerta visível na troca (não implementado).
- **R3 — usar GLM sem perceber em tarefa sensível:** mitigado por confinamento por repo +
  banner do wrapper.
- **R4 — DeepSeek redundante:** rebaixado a fallback fora da rota; reavaliar se seguir sem uso.
- **Vazamento por contexto:** a fronteira sensível/não-sensível vaza por import/prompt, não
  é limpa por arquivo → a estratégia é **confinamento por repo**, não filtro.

## Fase 1.5 — guardrail técnico (documentado, NÃO implementado)

Só necessário SE a decisão mudar para "GLM dentro do Afiação core". Aí vira obrigatório:
- o wrapper exporta um marcador de porta (ex.: `AFIACAO_MODEL_PORT=glm`);
- PreToolUse hook bloqueia paths sensíveis (`supabase/**`, `**/migrations/**`, `**/*.env`,
  dirs financeiro/auth) — **por path, não por termo** (termo → falso-positivo em massa →
  fadiga → guard desligado);
- banner exige confirmação explícita no início da sessão;
- path-guard é **rede de segurança**, não estratégia (o confinamento é a estratégia).

## Roadmap da decisão (2026-07-04)

- **Fase 0** — `/status` (Max vs Pro, pendente); GLM-no-core vs repo-neutro → **decidido: repo-neutro**.
- **Fase 1** — esta doc + invariante no CLAUDE.md. ← *atual*
- **Fase 2** — ativar GLM só em repo/worktree neutro; testar com tarefa pequena não-sensível.
- **Fase 3** — Codex: manter auto-update; propor alerta visível (sem aplicar).
- **Fase 4** — DeepSeek: fallback documentado; fora da rota default; reavaliar se sem uso.
- **Fase 5** — Antigravity/gcloud: adiar até haver carga Google real.
