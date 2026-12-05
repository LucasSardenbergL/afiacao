// assinar-manifest — assina e confere o manifest de auto-update do sayersync (fase 3).
//
//	assinar-manifest gerar <dir-novo>
//	    Gera as DUAS sementes (CI e recuperação) em <dir-novo>/ci.seed e <dir-novo>/recuperacao.seed
//	    (0600) e imprime SÓ as chaves públicas. Quem chama é o gerar-chaves-assinatura.sh, no
//	    terminal do founder — as sementes nunca aparecem na tela.
//	assinar [--chave-arquivo F] <manifest.json>
//	    Assina no lugar (grava o campo "sig"). Semente: do arquivo F (chave de recuperação) ou da env
//	    SAYERSYNC_ASSINATURA_CHAVE (o CI). Recusa chave que não esteja entre as confiáveis embutidas:
//	    assinatura que nenhum conector aceita só seria descoberta na loja.
//	verificar <manifest.json>
//	    Confere a assinatura contra as chaves embutidas (o mesmo que o conector faz). Exit 0 = confere.
//	chave-publica [--chave-arquivo F]
//	    Imprime a chave pública da semente (para conferir o arquivo de recuperação sem abri-lo).
//
// Exit: 0 ok · 1 recusado/erro · 2 uso inválido.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"sayersync/assinatura"
)

// manifest — mesmos campos e MESMA ordem do que o publicar.sh/release.sh gravam.
type manifest struct {
	Version string `json:"version"`
	SHA256  string `json:"sha256"`
	URL     string `json:"url"`
	Sig     string `json:"sig,omitempty"`
}

const envChave = "SAYERSYNC_ASSINATURA_CHAVE"

func main() {
	confiaveis, err := assinatura.Confiaveis()
	if err != nil {
		fmt.Fprintln(os.Stderr, "ERRO: chaves embutidas inválidas:", err)
		os.Exit(1)
	}
	os.Exit(run(os.Args[1:], os.Getenv, confiaveis, os.Stdout, os.Stderr))
}

func run(args []string, getenv func(string) string, confiaveis []ed25519.PublicKey, out, errw io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(errw, "uso: assinar-manifest gerar <dir> | assinar [--chave-arquivo F] <manifest> | verificar <manifest> | chave-publica [--chave-arquivo F]")
		return 2
	}
	cmd, resto := args[0], args[1:]
	arquivoChave := ""
	if len(resto) >= 2 && resto[0] == "--chave-arquivo" {
		arquivoChave, resto = resto[1], resto[2:]
	}
	falha := func(format string, a ...any) int {
		fmt.Fprintf(errw, "ERRO: "+format+"\n", a...)
		return 1
	}

	switch cmd {
	case "gerar":
		if len(resto) != 1 || arquivoChave != "" {
			return falha("uso: gerar <dir-novo>")
		}
		return gerar(resto[0], out, falha)

	case "chave-publica":
		if len(resto) != 0 {
			return falha("uso: chave-publica [--chave-arquivo F]")
		}
		semente, err := lerSemente(arquivoChave, getenv)
		if err != nil {
			return falha("%v", err)
		}
		pub, _ := assinatura.ChavePublica(semente)
		fmt.Fprintln(out, pub)
		return 0

	case "assinar":
		if len(resto) != 1 {
			return falha("uso: assinar [--chave-arquivo F] <manifest.json>")
		}
		semente, err := lerSemente(arquivoChave, getenv)
		if err != nil {
			return falha("%v", err)
		}
		pub := ed25519.NewKeyFromSeed(semente).Public().(ed25519.PublicKey)
		if !contem(confiaveis, pub) {
			return falha("a chave usada não está entre as confiáveis embutidas — nenhum conector aceitaria esta assinatura")
		}
		m, err := lerManifest(resto[0])
		if err != nil {
			return falha("%v", err)
		}
		if !strings.HasPrefix(m.URL, "https://") {
			return falha("url %q não é https — o conector recusaria", m.URL)
		}
		sig, err := assinatura.Assinar(semente, m.Version, m.SHA256, m.URL)
		if err != nil {
			return falha("%v", err)
		}
		m.Sig = sig
		// Confere o que vai gravar com o MESMO caminho do conector antes de gravar.
		if err := assinatura.Verificar(confiaveis, m.Version, m.SHA256, m.URL, m.Sig); err != nil {
			return falha("%v", err)
		}
		if err := gravarManifest(resto[0], m); err != nil {
			return falha("%v", err)
		}
		fmt.Fprintf(out, "ASSINADO %s %s\n", m.Version, m.SHA256)
		return 0

	case "verificar":
		if len(resto) != 1 || arquivoChave != "" {
			return falha("uso: verificar <manifest.json>")
		}
		m, err := lerManifest(resto[0])
		if err != nil {
			return falha("%v", err)
		}
		if err := assinatura.Verificar(confiaveis, m.Version, m.SHA256, m.URL, m.Sig); err != nil {
			return falha("%v", err)
		}
		fmt.Fprintf(out, "ASSINATURA_OK %s %s\n", m.Version, m.SHA256)
		return 0
	}
	fmt.Fprintf(errw, "subcomando desconhecido %q\n", cmd)
	return 2
}

func gerar(dir string, out io.Writer, falha func(string, ...any) int) int {
	if err := os.Mkdir(dir, 0o700); err != nil {
		return falha("criar %s (tem de ser um diretório NOVO): %v", dir, err)
	}
	var pubs [2]string
	for i, nome := range []string{"ci.seed", "recuperacao.seed"} {
		semente := make([]byte, ed25519.SeedSize)
		if _, err := rand.Read(semente); err != nil {
			return falha("gerar semente: %v", err)
		}
		conteudo := base64.StdEncoding.EncodeToString(semente) + "\n"
		f, err := os.OpenFile(filepath.Join(dir, nome), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return falha("criar %s: %v", nome, err)
		}
		if _, err := f.WriteString(conteudo); err != nil {
			f.Close()
			return falha("gravar %s: %v", nome, err)
		}
		if err := f.Close(); err != nil {
			return falha("fechar %s: %v", nome, err)
		}
		pubs[i], _ = assinatura.ChavePublica(semente)
	}
	fmt.Fprintf(out, "CHAVE_PUBLICA_CI=%s\nCHAVE_PUBLICA_RECUPERACAO=%s\n", pubs[0], pubs[1])
	return 0
}

func lerSemente(arquivo string, getenv func(string) string) ([]byte, error) {
	if arquivo != "" {
		b, err := os.ReadFile(arquivo)
		if err != nil {
			return nil, fmt.Errorf("ler a chave: %v", err)
		}
		return assinatura.DecodificarSemente(string(b))
	}
	v := getenv(envChave)
	if v == "" {
		return nil, errors.New("sem chave: passe --chave-arquivo ou defina " + envChave)
	}
	return assinatura.DecodificarSemente(v)
}

// lerManifest aceita SÓ um objeto JSON com as chaves exatas (caixa exata, sem repetição) e nada depois
// dele. O encoding/json do Go casa nomes sem caixa e uma chave repetida vence a anterior; o python do
// publicar.sh lê as exatas — sem esta trava, os dois poderiam olhar campos diferentes do MESMO arquivo.
func lerManifest(caminho string) (manifest, error) {
	var m manifest
	b, err := os.ReadFile(caminho)
	if err != nil {
		return m, fmt.Errorf("ler manifest: %v", err)
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	ilegivel := func(motivo string) (manifest, error) { return manifest{}, fmt.Errorf("manifest ilegível: %s", motivo) }
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return ilegivel("não é um objeto JSON")
	}
	campos := map[string]*string{"version": &m.Version, "sha256": &m.SHA256, "url": &m.URL, "sig": &m.Sig}
	vistos := map[string]bool{}
	for dec.More() {
		t, err := dec.Token()
		k, ok := t.(string)
		if err != nil || !ok {
			return ilegivel("chave inválida")
		}
		dst, conhecido := campos[k]
		if !conhecido {
			return ilegivel(fmt.Sprintf("campo inesperado %q", k))
		}
		if vistos[k] {
			return ilegivel(fmt.Sprintf("campo %q repetido", k))
		}
		vistos[k] = true
		if err := dec.Decode(dst); err != nil {
			return ilegivel(fmt.Sprintf("campo %q não é texto", k))
		}
	}
	if t, err := dec.Token(); err != nil || t != json.Delim('}') {
		return ilegivel("objeto não fecha")
	}
	if _, err := dec.Token(); err != io.EOF {
		return ilegivel("conteúdo depois do objeto")
	}
	return m, nil
}

func gravarManifest(caminho string, m manifest) error {
	b, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	tmp := caminho + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, caminho)
}

func contem(lista []ed25519.PublicKey, k ed25519.PublicKey) bool {
	for _, c := range lista {
		if bytes.Equal(c, k) {
			return true
		}
	}
	return false
}
