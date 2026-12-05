// update.go — auto-atualização diária do conector sayersync.
//
// Fluxo:
//  1. Busca o manifesto JSON em Config.UpdateManifestURL (bucket público do Supabase Storage)
//  2. Compara a versão do manifesto com a versão atual (semver, anti-downgrade)
//  3. Confere a ASSINATURA Ed25519 do manifesto (fase 3), baixa o novo binário e verifica o sha256
//  4. Instala Windows-safe: MOVE o exe em execução para <exe>.prev (backup) e MOVE
//     o <exe>.new para <exe> — nessa ordem, porque a imagem em uso no Windows pode
//     ser renomeada mas não sobrescrita (ver installBinary)
//  5. Reinicia o serviço (os.Exit → SCM OnFailure=restart) para ativar o novo binário
//  6. Backoff de falhas: ≥3 falhas de update → pausa 24h a partir da última falha. NUNCA troca um
//     binário saudável pelo .prev (falha de download/sha não instalou nada); o único resgate é o
//     exe AUSENTE com .prev válido (troca interrompida). Quebra no BOOT = recovery externo do SCM.
//
// Chamado uma vez por RunCycle quando a data mudou desde a última verificação.
//
// Segurança:
//   - UpdateManifestURL fica no bucket PÚBLICO `releases` do Supabase. Escrita: policies de
//     storage.objects (db/2026-10-11-bucket-releases-sayersync.sql e sucessoras) — quem escreve o
//     manifest NÃO decide mais sozinho o que roda na loja: desde a fase 3 o manifest tem de vir
//     ASSINADO (campo sig, Ed25519) por uma chave cuja pública está embutida (pacote assinatura,
//     chaves.go) — a do CI (secret do Environment sayersync-release) ou a de recuperação (offline,
//     com o founder). Master do app e o usuário-robô gravam no bucket, mas não têm nenhuma das duas.
//     A assinatura é conferida ANTES de baixar; o sha256 assinado amarra os bytes do .exe.
//   - A url do binário é FIXADA (urlBinarioEsperada): mesmo esquema https, mesmo host e mesma pasta
//     do manifest configurado, nome sayersync-<versao>.exe. Manifest apontando para outro lugar é
//     recusado; redirect para outra origem também (clienteSemRedirectExterno).
//   - sha256 verificado antes de instalar (falha → descarta o download, conta como falha).
//   - Anti-downgrade: só atualiza se manifest.version > current (semver estrito X.Y.Z, sem "v",
//     sem sufixo, sem zero à esquerda — o mesmo contrato de release.sh e src/lib/tint/release-sayersync.ts).
//   - Backoff: 3 falhas → pausa; a janela ancora na última FALHA (LastUpdateFailure) e expira
//     24h depois (NÃO trava para sempre).
//
// Spec: docs/superpowers/specs/2026-06-09-tint-sync-sayersystem-design.md §6.4
package main

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"sayersync/assinatura"
)

// UpdateManifest é o JSON lido do bucket público de releases.
type UpdateManifest struct {
	Version string `json:"version"` // semver sem prefixo "v": "0.2.0"
	SHA256  string `json:"sha256"`  // hex lowercase do binário Windows
	URL     string `json:"url"`     // URL pública do binário .exe
	Sig     string `json:"sig"`     // Ed25519 (base64) de assinatura.Mensagem(version, sha256, url) — fase 3
}

// chavesConfiaveis — chaves públicas em que este binário confia para instalar uma versão. Vêm de
// assinatura.ChavesProducao; os testes trocam por chaves de teste. Lista inválida ou vazia = nenhum
// update é instalado (fail-closed; o teste TestChavesProducao_validas barra isso no CI).
var chavesConfiaveis = carregarChavesConfiaveis()

func carregarChavesConfiaveis() []ed25519.PublicKey {
	ks, err := assinatura.Confiaveis()
	if err != nil {
		return nil
	}
	return ks
}

// crashLoopWindow é a janela de tempo para contagem de falhas do crash-loop guard.
const crashLoopWindow = 24 * time.Hour

// crashLoopThreshold é o número de falhas que liga a pausa do backoff (isCrashLoopGuardActive).
const crashLoopThreshold = 3

// exitCodeUpdateRestart é o código de saída após instalar um novo binário. O
// processo encerra com FALHA de propósito: o SCM do Windows (OnFailure=restart,
// ver svcConfig em main.go) relança o serviço a partir do exePath — agora o
// binário novo. Sem o relançamento o serviço continuaria executando a imagem
// antiga (movida para .prev) e a PRÓXIMA atualização falharia ao tentar
// substituir o .prev em uso.
const exitCodeUpdateRestart = 90

// restartService reinicia o serviço para ativar o binário recém-instalado.
// É uma variável para permitir override em testes; em produção NÃO retorna
// (os.Exit → SCM relança). Verificação ponta-a-ponta exige um balcão Windows real.
var restartService = func() {
	logger.Infof("update: reiniciando o serviço para ativar o novo binário (exit %d → SCM OnFailure=restart)", exitCodeUpdateRestart)
	os.Exit(exitCodeUpdateRestart)
}

// autoUpdateEnabled controla se o auto-update roda neste processo. Default true
// (modo serviço). O subcomando `once` (debug/manual) o desliga: um run de debug
// NÃO deve trocar o binário em produção nem os.Exit(90) fora do modelo de recovery
// do SCM — e evita corrida de arquivos com o serviço rodando em paralelo. (Codex F6/F7)
var autoUpdateEnabled = true

// ─────────────────────────────────────────────────────────────
// CheckAndApplyUpdate — ponto de entrada
// ─────────────────────────────────────────────────────────────

// CheckAndApplyUpdate verifica se há uma nova versão disponível e aplica a atualização.
// É idempotente e seguro chamar em cada ciclo: verifica uma vez por dia.
// Retorna nil se não há atualização necessária ou se a atualização foi bem-sucedida.
// Erros são logados mas não propagam para não interromper o ciclo de sync.
func CheckAndApplyUpdate(ctx context.Context, cfg *Config, st *State) {
	if !autoUpdateEnabled {
		return // desligado neste processo (ex.: subcomando `once`)
	}
	if cfg.UpdateManifestURL == "" {
		return // auto-update desativado
	}

	// Verifica uma vez por dia.
	if !shouldCheckUpdate(st) {
		return
	}

	// Registra a tentativa (independente de sucesso/falha).
	st.LastUpdateAttempt = time.Now().UTC().Format(time.RFC3339)

	// Verifica crash-loop guard antes de tentar.
	if isCrashLoopGuardActive(st) {
		logger.Warnf("update: crash-loop guard ativo (%d falhas em 24h) — pulando auto-update", st.UpdateFailCount)
		return
	}

	installed, err := doUpdate(ctx, cfg, st)
	if errors.Is(err, errManifestIndisponivel) {
		// Nem incrementa nem zera o guard: nada foi instalado, e zerar apagaria falhas reais
		// anteriores. LastUpdateAttempt já foi gravado acima (o throttle diário vale).
		logger.Warnf("update: %v — não conta para o crash-loop guard", err)
		return
	}
	if err != nil {
		logger.Errorf("update: falha na atualização: %v", err)
		st.UpdateFailCount++
		// Âncora da janela do crash-loop guard na FALHA real (não no throttle).
		st.LastUpdateFailure = time.Now().UTC().Format(time.RFC3339)

		// NÃO restaura o .prev por contagem: falha de download/sha/url não instalou nada, e trocar
		// o binário saudável pelo .prev era downgrade silencioso (revisão Codex 2026-12-04: com a
		// loja em 0.3.0 e .prev 0.2.6, três dias de um manifest 0.3.1 ruim a rebaixavam). O único
		// resgate legítimo é o exe AUSENTE (troca interrompida no meio do installBinary).
		resgatarExeAusente()
		return
	}

	// Sucesso: reseta o contador de falhas e a âncora da janela.
	st.UpdateFailCount = 0
	st.LastUpdateFailure = ""

	// Se um binário novo foi instalado, reinicia para ativá-lo. O processo atual
	// ainda executa a imagem antiga (movida para .prev), então só o relançamento
	// ativa o novo binário; além disso, sem ele a próxima atualização falharia ao
	// tentar substituir o .prev em uso. Em produção restartService não retorna.
	if installed {
		// Persiste ANTES de reiniciar: o os.Exit pula o SaveState gated do RunCycle.
		// Sem isso, após o restart o throttle ainda apontaria para ontem e um binário
		// publicado com versão errada (ex.: build sem ldflag → "dev") viraria loop
		// install→restart. Persistido, shouldCheckUpdate=false no mesmo dia → no
		// máximo 1 tentativa/dia. (Codex F1)
		if saveErr := SaveState(st); saveErr != nil {
			logger.Errorf("update: falha ao persistir state antes do restart: %v", saveErr)
		}
		restartService()
	}
}

// ─────────────────────────────────────────────────────────────
// shouldCheckUpdate — verifica se deve tentar update hoje
// ─────────────────────────────────────────────────────────────

func shouldCheckUpdate(st *State) bool {
	if st.LastUpdateAttempt == "" {
		return true
	}
	last, err := time.Parse(time.RFC3339, st.LastUpdateAttempt)
	if err != nil {
		return true
	}
	// Verifica uma vez por dia (UTC).
	now := time.Now().UTC()
	return last.UTC().Format("2006-01-02") != now.Format("2006-01-02")
}

// isCrashLoopGuardActive retorna true se o guard de crash-loop está ativo.
// O guard ativa quando UpdateFailCount >= crashLoopThreshold E a última FALHA
// foi dentro da janela de 24h.
//
// A janela ancora em LastUpdateFailure (não LastUpdateAttempt): o throttle diário
// renova LastUpdateAttempt para "agora" em TODA passagem — inclusive quando o guard
// pula a tentativa — então usá-lo como âncora fazia a janela nunca envelhecer e o
// guard travar para sempre (P2). Ancorando na última falha real, a janela expira
// 24h após a 3ª falha e uma nova tentativa volta a rodar.
func isCrashLoopGuardActive(st *State) bool {
	if st.UpdateFailCount < crashLoopThreshold {
		return false
	}
	if st.LastUpdateFailure == "" {
		return false
	}
	last, err := time.Parse(time.RFC3339, st.LastUpdateFailure)
	if err != nil {
		return false
	}
	elapsed := time.Since(last)
	if elapsed < 0 {
		// Timestamp no futuro (clock skew / state corrompido): time.Since negativo
		// manteria o guard ativo até "futuro + 24h", pausando updates por tempo
		// indefinido. Fail-open — não confiar na âncora corrompida. (Codex F8)
		return false
	}
	return elapsed < crashLoopWindow
}

// ─────────────────────────────────────────────────────────────
// doUpdate — baixa e instala a nova versão
// ─────────────────────────────────────────────────────────────

// doUpdate retorna (installed, err): installed=true só quando um binário novo foi
// de fato colocado no lugar (dispara o restart em CheckAndApplyUpdate). "Já é a
// versão mais recente" retorna (false, nil).
// errManifestIndisponivel marca a falha de BUSCAR o manifesto (rede fora, 404, JSON inválido).
// Ela NÃO conta para o crash-loop guard: acontece antes de qualquer troca de binário — não há o
// que reverter —, e o restorePrev troca exe↔.prev sem comparar versão. Contando, 3 dias de rede
// ou Storage fora (throttle 1×/dia) restauravam um .prev obsoleto: downgrade silencioso no próximo
// restart. O crash-loop de BOOT já tem o recovery externo do SCM (rollback + quarentena).
// Decisão de 2026-10-11 (Fable + Codex, unânimes).
var errManifestIndisponivel = errors.New("manifesto indisponível")

func doUpdate(ctx context.Context, cfg *Config, st *State) (bool, error) {
	// 1. Busca o manifesto.
	manifest, err := fetchManifest(ctx, cfg.UpdateManifestURL)
	if err != nil {
		return false, fmt.Errorf("doUpdate: buscar manifesto: %w: %w", errManifestIndisponivel, err)
	}

	// 2. Compara versões (anti-downgrade: só atualiza se manifest.version > current).
	if !isNewerVersion(manifest.Version, Version) {
		logger.Infof("update: versão atual %q já é a mais recente (manifesto: %q)", Version, manifest.Version)
		return false, nil
	}
	// Quarentena (Codex F2): se esta versão já causou um rollback, NÃO reinstala —
	// senão o binário restaurado reinstalaria o mesmo manifesto ruim no dia seguinte
	// (brick diário). Só desbloqueia quando o manifesto publicar uma versão diferente.
	if isQuarantined(manifest.Version, st) {
		logger.Warnf("update: versão %q quarentenada (causou rollback anterior) — pulando até o manifesto publicar outra", manifest.Version)
		return false, nil
	}

	// Gate F5 (Codex): não ativa um update sem a rede de recuperação no lugar.
	// Verifica/repara as failure actions do serviço ANTES de baixar; se não der,
	// pula — melhor ficar na versão atual do que ativar uma sem rollback automático.
	if err := ensureRecoveryConfigured(); err != nil {
		return false, fmt.Errorf("doUpdate: %w", err)
	}

	logger.Infof("update: nova versão disponível %q (atual: %q) — baixando", manifest.Version, Version)

	// 3. A url do binário tem de ser A que o manifest configurado implica — mesmo host, mesma
	//    pasta, sayersync-<versao>.exe. Sem isto, quem escrevesse o manifest apontava a loja para
	//    um servidor próprio com sha próprio.
	esperada, err := urlBinarioEsperada(cfg.UpdateManifestURL, manifest.Version)
	if err != nil {
		return false, fmt.Errorf("doUpdate: %w", err)
	}
	if manifest.URL != esperada {
		return false, fmt.Errorf("doUpdate: url do binário recusada: manifest diz %q, só aceito %q", manifest.URL, esperada)
	}

	// 3b. Assinatura (fase 3): o manifest tem de vir assinado por uma chave embutida. Sem isto,
	//     quem gravasse no bucket (master do app, robô do CI) escolhia o binário e o sha256.
	if err := assinatura.Verificar(chavesConfiaveis, manifest.Version, manifest.SHA256, manifest.URL, manifest.Sig); err != nil {
		return false, fmt.Errorf("doUpdate: %w", err)
	}

	// 4. Baixa o binário.
	binData, err := downloadBinary(ctx, manifest.URL)
	if err != nil {
		return false, fmt.Errorf("doUpdate: baixar binário: %w", err)
	}

	// 5. Verifica sha256.
	if err := verifySHA256(binData, manifest.SHA256); err != nil {
		return false, fmt.Errorf("doUpdate: sha256 inválido: %w", err)
	}

	// 6. Instala (move-aside-then-place Windows-safe).
	if err := installBinary(binData); err != nil {
		return false, fmt.Errorf("doUpdate: instalar binário: %w", err)
	}

	// Registra a versão recém-instalada para o rollback externo saber QUAL versão
	// quarentenar se ela quebrar no boot; e limpa qualquer quarentena anterior —
	// esta versão a supera. Persistido antes do restart por CheckAndApplyUpdate. (Codex F2)
	st.PendingUpdateVersion = manifest.Version
	st.QuarantinedVersion = ""

	logger.Infof("update: versão %q instalada — reiniciando o serviço para ativar", manifest.Version)
	return true, nil
}

// ─────────────────────────────────────────────────────────────
// fetchManifest
// ─────────────────────────────────────────────────────────────

func fetchManifest(ctx context.Context, manifestURL string) (*UpdateManifest, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, manifestURL, nil)
	if err != nil {
		return nil, fmt.Errorf("criar request: %w", err)
	}

	cli := clienteSemRedirectExterno(30 * time.Second)
	resp, err := cli.Do(req)
	if err != nil {
		return nil, fmt.Errorf("GET manifesto: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET manifesto: HTTP %d", resp.StatusCode)
	}

	var manifest UpdateManifest
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&manifest); err != nil {
		return nil, fmt.Errorf("decodificar manifesto: %w", err)
	}
	if manifest.Version == "" || manifest.SHA256 == "" || manifest.URL == "" {
		return nil, fmt.Errorf("manifesto incompleto: version=%q sha256=%q url=%q",
			manifest.Version, manifest.SHA256, manifest.URL)
	}
	return &manifest, nil
}

// ─────────────────────────────────────────────────────────────
// downloadBinary
// ─────────────────────────────────────────────────────────────

func downloadBinary(ctx context.Context, binURL string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, binURL, nil)
	if err != nil {
		return nil, fmt.Errorf("criar request de download: %w", err)
	}

	cli := clienteSemRedirectExterno(5 * time.Minute)
	resp, err := cli.Do(req)
	if err != nil {
		return nil, fmt.Errorf("GET binário: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET binário: HTTP %d", resp.StatusCode)
	}

	// Limita a 100 MB para evitar download malicioso.
	const maxBinarySize = 100 * 1024 * 1024
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBinarySize+1))
	if err != nil {
		return nil, fmt.Errorf("ler binário: %w", err)
	}
	if int64(len(data)) > maxBinarySize {
		return nil, fmt.Errorf("binário muito grande (> 100 MB)")
	}
	return data, nil
}

// ─────────────────────────────────────────────────────────────
// verifySHA256
// ─────────────────────────────────────────────────────────────

func verifySHA256(data []byte, expectedHex string) error {
	sum := sha256.Sum256(data)
	got := hex.EncodeToString(sum[:])
	// Compara em lowercase para evitar falha por case.
	if strings.ToLower(got) != strings.ToLower(expectedHex) {
		return fmt.Errorf("sha256 esperado %q, calculado %q", expectedHex, got)
	}
	return nil
}

// ─────────────────────────────────────────────────────────────
// installBinary
// ─────────────────────────────────────────────────────────────

// executablePath resolve o caminho real (symlinks resolvidos) do executável em
// execução. É uma variável para permitir override em testes (mesmo padrão de
// `var stateDir` em state.go), já que installBinary/restorePrev operam sobre ele.
var executablePath = func() (string, error) {
	exe, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("determinar caminho do executável: %w", err)
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return "", fmt.Errorf("resolver symlinks do executável: %w", err)
	}
	return exe, nil
}

// renameFile é os.Rename isolado em variável para permitir simular falha do passo
// de "colocar o novo binário" em testes (cobertura do rollback).
var renameFile = os.Rename

// installBinary instala o novo binário de forma Windows-safe:
//  1. Grava o novo binário em <exe>.new
//  2. MOVE (rename) o exe atual em execução para <exe>.prev
//  3. MOVE (rename) o <exe>.new para <exe>
//
// Por que mover o exe em uso ANTES de colocar o novo (e não sobrescrevê-lo):
// no Windows a imagem em execução fica travada — não pode ser SOBRESCRITA nem
// APAGADA — mas PODE ser renomeada/movida. Movendo-a para .prev primeiro, o
// destino (exePath) deixa de existir e o passo 3 não esbarra em sharing violation.
// O processo continua executando a imagem antiga (agora em .prev) até reiniciar;
// o restart pós-install (ver CheckAndApplyUpdate) é o que ativa o novo binário.
//
// Se o passo 3 falhar depois do passo 2, faz rollback (devolve o exe original ao
// lugar) para nunca deixar o serviço sem binário no exePath.
func installBinary(data []byte) error {
	exePath, err := executablePath()
	if err != nil {
		return err
	}

	newPath := exePath + ".new"
	prevPath := exePath + ".prev"

	// 1. Grava o novo binário ao lado.
	if err := os.WriteFile(newPath, data, 0755); err != nil { //nolint:gosec
		return fmt.Errorf("gravar binário .new: %w", err)
	}

	// 2. Move o exe ATUAL (em execução) para .prev — backup É o move, não cópia.
	//    Substitui um .prev anterior se existir (os.Rename é REPLACE_EXISTING).
	if err := renameFile(exePath, prevPath); err != nil {
		_ = os.Remove(newPath)
		return fmt.Errorf("mover exe atual para .prev: %w", err)
	}

	// 3. Coloca o novo binário no lugar do exe (destino já não existe).
	if err := renameFile(newPath, exePath); err != nil {
		// Rollback: devolve o exe original ao lugar para não deixar o serviço sem binário.
		if rbErr := renameFile(prevPath, exePath); rbErr != nil {
			return fmt.Errorf("colocar .new no exe: %w; ROLLBACK FALHOU — exe ficou em %s: %v", err, prevPath, rbErr)
		}
		_ = os.Remove(newPath)
		return fmt.Errorf("colocar .new no exe (rollback ok): %w", err)
	}

	return nil
}

// ─────────────────────────────────────────────────
// resgatarExeAusente — único resgate do caminho de falha
// ─────────────────────────────────────────────────

// resgatarExeAusente devolve o <exe>.prev ao lugar SÓ quando o exe sumiu (troca interrompida
// entre os dois renames do installBinary, ou o rollback dele falhou). Nesse estado o .prev é a
// imagem que está rodando — não é downgrade. Com o exe presente não toca em nada: trocar um
// binário saudável pelo .prev por contagem de falhas era o downgrade que este arquivo removeu.
func resgatarExeAusente() {
	exePath, err := executablePath()
	if err != nil {
		logger.Errorf("update: resgate: %v", err)
		return
	}
	if _, err := os.Stat(exePath); !errors.Is(err, fs.ErrNotExist) {
		return // exe presente (ou erro que não é "ausente"): nada a resgatar
	}
	prevPath := exePath + ".prev"
	info, err := os.Stat(prevPath)
	if err != nil || info.Size() == 0 {
		logger.Errorf("update: exe AUSENTE e .prev indisponível (%s) — reparo manual necessário", prevPath)
		return
	}
	if err := renameWithRetry(prevPath, exePath); err != nil {
		logger.Errorf("update: exe AUSENTE e falhou devolver o .prev: %v", err)
		return
	}
	logger.Warnf("update: exe estava ausente — .prev devolvido ao lugar")
}

// ─────────────────────────────────────────────────
// urlBinarioEsperada / clienteSemRedirectExterno — fixação da origem
// ─────────────────────────────────────────────────

// urlReleaseExigeHTTPS só é desligado por testes (httptest serve http). Em produção, uma
// update_manifest_url sem https faz o update recusar — falha fechada.
var urlReleaseExigeHTTPS = true

// urlBinarioEsperada devolve a ÚNICA url aceitável para o binário da versão: mesmo esquema, mesmo
// host e mesma pasta do manifest configurado (config.json, escrito pelo instalador na loja), nome
// sayersync-<versao>.exe — exatamente o que release.sh e a aba de publicação gravam.
func urlBinarioEsperada(manifestURL, versao string) (string, error) {
	if _, _, _, ok := parseSemver(versao); !ok {
		return "", fmt.Errorf("versão do manifest %q fora do semver estrito X.Y.Z", versao)
	}
	u, err := url.Parse(manifestURL)
	if err != nil {
		return "", fmt.Errorf("update_manifest_url inválida: %w", err)
	}
	if u.Scheme != "https" && (urlReleaseExigeHTTPS || u.Scheme != "http") {
		return "", fmt.Errorf("update_manifest_url %q não é https — auto-update recusado", manifestURL)
	}
	if u.Host == "" || u.User != nil {
		return "", fmt.Errorf("update_manifest_url %q sem host válido", manifestURL)
	}
	esperada := url.URL{
		Scheme: u.Scheme,
		Host:   u.Host,
		Path:   path.Join(path.Dir(u.Path), "sayersync-"+versao+".exe"),
	}
	return esperada.String(), nil
}

// clienteSemRedirectExterno segue redirect só para o MESMO esquema+host da requisição original.
func clienteSemRedirectExterno(timeout time.Duration) *http.Client {
	return &http.Client{
		Timeout: timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 5 {
				return errors.New("redirects demais")
			}
			orig := via[0].URL
			if req.URL.Scheme != orig.Scheme || req.URL.Host != orig.Host {
				return fmt.Errorf("redirect para outra origem recusado: %s://%s", req.URL.Scheme, req.URL.Host)
			}
			return nil
		},
	}
}

// ─────────────────────────────────────────────────────────────
// isNewerVersion — comparação semver simples (sem dep extra)
// ─────────────────────────────────────────────────────────────

// isNewerVersion retorna true se candidateVersion > currentVersion (semver estrito, ver parseSemver).
// Compara os três componentes (major.minor.patch) numericamente.
// Anti-downgrade: retorna false se candidateVersion <= currentVersion.
// Exceção: se a versão atual for uma build de desenvolvimento (não parseável como semver,
// ex.: "dev"), qualquer versão de release válida é considerada "mais nova" — permite
// que builds de teste sejam substituídos por releases reais.
func isNewerVersion(candidate, current string) bool {
	cMaj, cMin, cPat, ok1 := parseSemver(candidate)
	curMaj, curMin, curPat, ok2 := parseSemver(current)
	if !ok1 {
		// Candidato não é semver válido → não atualiza (seguro por default).
		return false
	}
	if !ok2 {
		// Versão atual não é semver (ex.: "dev") → qualquer release válido é mais novo.
		return true
	}
	if cMaj != curMaj {
		return cMaj > curMaj
	}
	if cMin != curMin {
		return cMin > curMin
	}
	return cPat > curPat
}

// semverEstrito é o contrato ÚNICO de versão (release.sh, src/lib/tint/release-sayersync.ts e o
// nome do objeto no bucket): X.Y.Z decimal, sem "v", sem sufixo, sem zero à esquerda.
var semverEstrito = regexp.MustCompile(`^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`)

// parseSemver extrai (major, minor, patch) de uma versão no contrato semverEstrito.
// "v1.2.3", "1.2.3-beta" e "01.2.3" → ok=false (antes eram aceitos). Candidato inválido não
// atualiza; versão ATUAL inválida conta como build de desenvolvimento (isNewerVersion).
func parseSemver(v string) (major, minor, patch int, ok bool) {
	m := semverEstrito.FindStringSubmatch(v)
	if m == nil {
		return 0, 0, 0, false
	}
	maj, err1 := strconv.Atoi(m[1])
	min, err2 := strconv.Atoi(m[2])
	pat, err3 := strconv.Atoi(m[3])
	if err1 != nil || err2 != nil || err3 != nil {
		return 0, 0, 0, false // estouro de int
	}
	return maj, min, pat, true
}
