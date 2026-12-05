package main

// Fase 3 — o conector só instala manifest ASSINADO por uma chave embutida. Estes testes provam a
// trava no caminho real (doUpdate contra um Storage simulado), com o controle verde ao lado: o
// mesmo manifest, assinado pela chave certa, instala.

import (
	"context"
	"crypto/ed25519"
	"errors"
	"os"
	"strings"
	"testing"

	"sayersync/assinatura"
)

// Sementes FIXAS de teste (não são as de produção — essas nunca estão no repo).
var (
	sementeTeste       = []byte("sayersync-teste-chave-ci-000000!") // 32 bytes
	sementeRecuperacao = []byte("sayersync-teste-chave-recupera!!") // 32 bytes
	sementeIntrusa     = []byte("sayersync-teste-chave-intrusa-!!") // 32 bytes, NÃO confiável
)

func pubDe(semente []byte) ed25519.PublicKey {
	return ed25519.NewKeyFromSeed(semente).Public().(ed25519.PublicKey)
}

// O binário de teste confia nas chaves de teste (CI + recuperação), como o de produção confia nas
// de produção. Cada teste que mexe na lista restaura no Cleanup.
func init() {
	chavesConfiaveis = []ed25519.PublicKey{pubDe(sementeTeste), pubDe(sementeRecuperacao)}
}

func trocarChaves(t *testing.T, ks []ed25519.PublicKey) {
	t.Helper()
	orig := chavesConfiaveis
	chavesConfiaveis = ks
	t.Cleanup(func() { chavesConfiaveis = orig })
}

func reassinar(t *testing.T, semente []byte) func(m *UpdateManifest) {
	return func(m *UpdateManifest) {
		sig, err := assinatura.Assinar(semente, m.Version, m.SHA256, m.URL)
		if err != nil {
			t.Fatalf("assinar no teste: %v", err)
		}
		m.Sig = sig
	}
}

func esperarRecusaDeAssinatura(t *testing.T, exe string, installed bool, err error) {
	t.Helper()
	if installed || err == nil || !errors.Is(err, assinatura.ErrAssinatura) {
		t.Fatalf("esperava recusa DE ASSINATURA; installed=%v err=%v", installed, err)
	}
	if got, _ := os.ReadFile(exe); string(got) != "OLD" {
		t.Errorf("exe trocado apesar da recusa: %q", got)
	}
}

// Controle: assinado pela chave do CI → instala.
func TestDoUpdate_assinado_instala(t *testing.T) {
	exe := withFakeExe(t, "OLD")
	bin := []byte("NEW")
	url := serveReleaseAssinado(t, "999.0.0", sha256Hex(bin), bin, nil, nil)

	installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
	if !installed || err != nil {
		t.Fatalf("esperava instalar; installed=%v err=%v", installed, err)
	}
	if got, _ := os.ReadFile(exe); string(got) != "NEW" {
		t.Errorf("exe = %q, quer NEW", got)
	}
	// Controle do contador usado nas recusas: o caminho feliz baixa o .exe exatamente uma vez.
	if n := downloadsDoExe(t, url); n != 1 {
		t.Errorf("downloads do .exe = %d, quer 1", n)
	}
}

// A chave de RECUPERAÇÃO também é confiável — é ela que assina a troca da chave do CI.
func TestDoUpdate_assinadoPelaRecuperacao_instala(t *testing.T) {
	exe := withFakeExe(t, "OLD")
	bin := []byte("NEW")
	url := serveReleaseAssinado(t, "999.0.0", sha256Hex(bin), bin, nil, reassinar(t, sementeRecuperacao))

	installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
	if !installed || err != nil {
		t.Fatalf("esperava instalar com a chave de recuperação; installed=%v err=%v", installed, err)
	}
	if got, _ := os.ReadFile(exe); string(got) != "NEW" {
		t.Errorf("exe = %q, quer NEW", got)
	}
}

// O ataque que a fase 3 fecha: quem grava no bucket troca binário E sha256, mas não sabe assinar.
func TestDoUpdate_recusas(t *testing.T) {
	maligno := []byte("MALIGNO")
	casos := []struct {
		nome string
		bin  []byte
		sha  string
		pos  func(t *testing.T) func(m *UpdateManifest)
	}{
		{"sem_sig", maligno, sha256Hex(maligno), func(t *testing.T) func(m *UpdateManifest) {
			return func(m *UpdateManifest) { m.Sig = "" }
		}},
		{"chave_intrusa", maligno, sha256Hex(maligno), func(t *testing.T) func(m *UpdateManifest) {
			return reassinar(t, sementeIntrusa)
		}},
		// sig legítima do binário bom, sha trocado para o do maligno (que é o servido).
		{"sha_trocado_depois_de_assinar", maligno, sha256Hex([]byte("NEW")), func(t *testing.T) func(m *UpdateManifest) {
			return func(m *UpdateManifest) { m.SHA256 = sha256Hex(maligno) }
		}},
		{"sig_lixo", maligno, sha256Hex(maligno), func(t *testing.T) func(m *UpdateManifest) {
			return func(m *UpdateManifest) { m.Sig = "nao-e-base64!!" }
		}},
		{"sig_truncada", maligno, sha256Hex(maligno), func(t *testing.T) func(m *UpdateManifest) {
			return func(m *UpdateManifest) { m.Sig = m.Sig[:20] }
		}},
		// mesma sig, sha em MAIÚSCULAS: o mesmo binário, mas fora da forma canônica — recusado.
		{"sha_maiusculo", maligno, sha256Hex(maligno), func(t *testing.T) func(m *UpdateManifest) {
			return func(m *UpdateManifest) { m.SHA256 = strings.ToUpper(m.SHA256) }
		}},
	}
	for _, c := range casos {
		t.Run(c.nome, func(t *testing.T) {
			exe := withFakeExe(t, "OLD")
			url := serveReleaseAssinado(t, "999.0.0", c.sha, c.bin, nil, c.pos(t))
			installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
			esperarRecusaDeAssinatura(t, exe, installed, err)
			// A assinatura é conferida ANTES do download: o binário maligno nem chega ao disco.
			if n := downloadsDoExe(t, url); n != 0 {
				t.Errorf("baixou o .exe %d vez(es) apesar da assinatura recusada", n)
			}
		})
	}
}

// Binário sem chave embutida não instala NADA (fail-closed), nem manifest bem assinado.
func TestDoUpdate_semChavesEmbutidas_recusaTudo(t *testing.T) {
	trocarChaves(t, nil)
	exe := withFakeExe(t, "OLD")
	bin := []byte("NEW")
	url := serveReleaseAssinado(t, "999.0.0", sha256Hex(bin), bin, nil, nil)

	installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
	esperarRecusaDeAssinatura(t, exe, installed, err)
}

// A lista de PRODUÇÃO tem de ser utilizável: as duas chaves (CI e recuperação), válidas e
// distintas. Lista vazia/inválida faria o conector recusar todo update — e só se descobriria na
// loja, sem caminho de volta além de reinstalar à mão.
func TestChavesProducao_validas(t *testing.T) {
	ks, err := assinatura.Confiaveis()
	if err != nil {
		t.Fatalf("chaves de produção inválidas: %v", err)
	}
	if len(ks) != 2 {
		t.Fatalf("esperava 2 chaves de produção (CI + recuperação), há %d", len(ks))
	}
	if carregarChavesConfiaveis() == nil {
		t.Fatal("carregarChavesConfiaveis devolveu nil com a lista de produção")
	}
}
