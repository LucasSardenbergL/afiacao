package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"sayersync/assinatura"
)

const manifestOK = `{"version":"0.3.2","sha256":"` + "9a9423ceab25354c7afddc9dab6068643354b8d15ed0c711d31f7cf59c699860" +
	`","url":"https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/sayersync-0.3.2.exe"}`

func rodar(t *testing.T, env map[string]string, confiaveis []ed25519.PublicKey, args ...string) (int, string, string) {
	t.Helper()
	var out, errw bytes.Buffer
	code := run(args, func(k string) string { return env[k] }, confiaveis, &out, &errw)
	return code, out.String(), errw.String()
}

// gerar → as públicas impressas correspondem às sementes gravadas; assinar com a do CI (env) e
// com a de recuperação (arquivo) → verificar confere; nada secreto sai no stdout.
func TestFluxoCompleto(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "chaves")
	code, out, errw := rodar(t, nil, nil, "gerar", dir)
	if code != 0 {
		t.Fatalf("gerar: code=%d err=%s", code, errw)
	}
	ci, _ := os.ReadFile(filepath.Join(dir, "ci.seed"))
	rec, _ := os.ReadFile(filepath.Join(dir, "recuperacao.seed"))
	if strings.Contains(out, strings.TrimSpace(string(ci))) || strings.Contains(out, strings.TrimSpace(string(rec))) {
		t.Fatal("gerar imprimiu uma semente no stdout")
	}
	for _, nome := range []string{"ci.seed", "recuperacao.seed"} {
		if fi, _ := os.Stat(filepath.Join(dir, nome)); fi == nil || fi.Mode().Perm() != 0o600 {
			t.Fatalf("%s sem permissão 0600", nome)
		}
	}
	var pubs []string
	for _, l := range strings.Split(strings.TrimSpace(out), "\n") {
		pubs = append(pubs, l[strings.Index(l, "=")+1:])
	}
	confiaveis, err := assinatura.DecodificarChaves(pubs)
	if err != nil || len(confiaveis) != 2 {
		t.Fatalf("públicas impressas inválidas: %v (%q)", err, out)
	}

	m := filepath.Join(t.TempDir(), "manifest.json")
	_ = os.WriteFile(m, []byte(manifestOK), 0o644)
	if code, _, errw := rodar(t, map[string]string{envChave: string(ci)}, confiaveis, "assinar", m); code != 0 {
		t.Fatalf("assinar (CI): %s", errw)
	}
	if code, out, errw := rodar(t, nil, confiaveis, "verificar", m); code != 0 || !strings.HasPrefix(out, "ASSINATURA_OK 0.3.2 ") {
		t.Fatalf("verificar (CI): code=%d out=%q err=%s", code, out, errw)
	}
	recArq := filepath.Join(dir, "recuperacao.seed")
	if code, _, errw := rodar(t, nil, confiaveis, "assinar", "--chave-arquivo", recArq, m); code != 0 {
		t.Fatalf("assinar (recuperação): %s", errw)
	}
	if code, _, _ := rodar(t, nil, confiaveis, "verificar", m); code != 0 {
		t.Fatal("verificar (recuperação) recusou")
	}
	if code, out, _ := rodar(t, nil, nil, "chave-publica", "--chave-arquivo", recArq); code != 0 || strings.TrimSpace(out) != pubs[1] {
		t.Fatalf("chave-publica não bate com a impressa no gerar: %q", out)
	}
	// gerar de novo no mesmo diretório é recusado (não sobrescreve chave existente).
	if code, _, _ := rodar(t, nil, nil, "gerar", dir); code != 1 {
		t.Fatalf("gerar sobre diretório existente devia recusar, code=%d", code)
	}
}

func TestRecusas(t *testing.T) {
	semente := []byte("sayersync-teste-chave-ci-000000!")
	outra := []byte("sayersync-teste-chave-intrusa-!!")
	pub := ed25519.NewKeyFromSeed(semente).Public().(ed25519.PublicKey)
	env := map[string]string{envChave: sementeB64(semente)}
	escrever := func(conteudo string) string {
		p := filepath.Join(t.TempDir(), "manifest.json")
		_ = os.WriteFile(p, []byte(conteudo), 0o644)
		return p
	}

	// chave fora da lista confiável: não assina.
	if code, _, errw := rodar(t, map[string]string{envChave: sementeB64(outra)}, []ed25519.PublicKey{pub}, "assinar", escrever(manifestOK)); code != 1 || !strings.Contains(errw, "confiáveis") {
		t.Fatalf("chave não confiável devia recusar: code=%d err=%s", code, errw)
	}
	// url http: não assina.
	if code, _, _ := rodar(t, env, []ed25519.PublicKey{pub}, "assinar", escrever(strings.Replace(manifestOK, "https://", "http://", 1))); code != 1 {
		t.Fatal("url http devia recusar")
	}
	// campo desconhecido: manifest ilegível.
	if code, _, _ := rodar(t, env, []ed25519.PublicKey{pub}, "assinar", escrever(strings.Replace(manifestOK, `"version"`, `"extra":1,"version"`, 1))); code != 1 {
		t.Fatal("campo desconhecido devia recusar")
	}
	// variantes que o encoding/json aceitaria em silêncio.
	for nome, conteudo := range map[string]string{
		"caixa_diferente": strings.Replace(manifestOK, `"version"`, `"Version"`, 1),
		"chave_repetida":  strings.Replace(manifestOK, `{"version":"0.3.2",`, `{"version":"0.3.2","version":"0.3.3",`, 1),
		"lixo_depois":     manifestOK + `{"version":"9.9.9"}`,
		"valor_nao_texto": strings.Replace(manifestOK, `"0.3.2"`, `32`, 1),
	} {
		if code, _, _ := rodar(t, env, []ed25519.PublicKey{pub}, "assinar", escrever(conteudo)); code != 1 {
			t.Errorf("%s: devia recusar", nome)
		}
	}
	// sem chave nenhuma.
	if code, _, _ := rodar(t, nil, []ed25519.PublicKey{pub}, "assinar", escrever(manifestOK)); code != 1 {
		t.Fatal("sem chave devia recusar")
	}
	// assinado e depois adulterado: verificar recusa.
	p := escrever(manifestOK)
	if code, _, errw := rodar(t, env, []ed25519.PublicKey{pub}, "assinar", p); code != 0 {
		t.Fatalf("assinar: %s", errw)
	}
	b, _ := os.ReadFile(p)
	_ = os.WriteFile(p, bytes.Replace(b, []byte("9a9423ce"), []byte("0a9423ce"), 1), 0o644)
	if code, _, _ := rodar(t, nil, []ed25519.PublicKey{pub}, "verificar", p); code != 1 {
		t.Fatal("manifest adulterado depois de assinado devia recusar")
	}
	// uso inválido.
	if code, _, _ := rodar(t, nil, nil); code != 2 {
		t.Fatal("sem argumento devia sair 2")
	}
}

func sementeB64(semente []byte) string { return base64.StdEncoding.EncodeToString(semente) }
