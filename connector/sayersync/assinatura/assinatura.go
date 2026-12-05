// Package assinatura — assinatura Ed25519 do manifest de auto-update do sayersync (fase 3).
//
// Por quê: o conector instala, como LocalSystem, o binário que o manifest manda. Até a fase 2 a
// única trava era o sha256 que o PRÓPRIO manifest traz — então quem conseguisse gravar no bucket
// `releases` (qualquer master do app, ou quem roubasse a senha do usuário-robô do CI) decidia o que
// roda no PC da loja. Agora o conector só instala manifest assinado por uma chave cuja PÚBLICA vem
// embutida no binário (chaves.go), e cuja privada não está com nenhum dos dois:
//   - chave do CI: secret SAYERSYNC_ASSINATURA_CHAVE do Environment `sayersync-release` (só o job
//     aprovado pelo founder, na main, a vê);
//   - chave de recuperação: offline, com o founder — para assinar a versão que troca a do CI se ela
//     vazar ou se perder (sem ela, a única saída seria reinstalar o conector à mão em cada loja).
//
// O que é assinado: uma mensagem canônica com separação de domínio, não os bytes do JSON (o JSON
// pode ser reformatado sem mudar o sentido; os campos não):
//
//	sayersync-manifest-v1\n<version>\n<sha256>\n<url>\n
//
// Versão em semver estrito, sha256 em hex minúsculo de 64 dígitos, url absoluta — validados ANTES de
// montar a mensagem, para que dois manifests com o mesmo sentido não tenham duas mensagens.
// Replay de um manifest antigo legítimo é barrado pelo anti-downgrade do conector, não aqui.
package assinatura

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

// Dominio separa esta assinatura de qualquer outro uso da mesma chave.
const Dominio = "sayersync-manifest-v1"

var (
	semverEstrito = regexp.MustCompile(`^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`)
	shaHexMinusc  = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// ErrAssinatura marca toda recusa de assinatura (ausente, malformada, de chave desconhecida, ou que
// não confere). O conector trata como falha de update: não instala, entra no backoff.
var ErrAssinatura = errors.New("assinatura do manifest recusada")

// Mensagem monta os bytes assinados. Recusa campos fora do formato canônico.
func Mensagem(version, sha256Hex, binURL string) ([]byte, error) {
	if !semverEstrito.MatchString(version) {
		return nil, fmt.Errorf("version %q não é semver X.Y.Z estrito", version)
	}
	if !shaHexMinusc.MatchString(sha256Hex) {
		return nil, fmt.Errorf("sha256 %q não é hex minúsculo de 64 dígitos", sha256Hex)
	}
	// O ESQUEMA (https) e o caminho exato são do conector (urlBinarioEsperada) e da ferramenta de
	// assinar; aqui só o que torna a mensagem inequívoca: url absoluta, de uma linha.
	u, err := url.Parse(binURL)
	if err != nil || u.Scheme == "" || u.Host == "" || strings.ContainsAny(binURL, "\n\r") {
		return nil, fmt.Errorf("url %q não é absoluta de uma linha", binURL)
	}
	return []byte(Dominio + "\n" + version + "\n" + sha256Hex + "\n" + binURL + "\n"), nil
}

// Assinar devolve a assinatura (base64 padrão) dos campos com a chave derivada da semente.
func Assinar(semente []byte, version, sha256Hex, binURL string) (string, error) {
	if len(semente) != ed25519.SeedSize {
		return "", fmt.Errorf("semente com %d bytes, esperado %d", len(semente), ed25519.SeedSize)
	}
	msg, err := Mensagem(version, sha256Hex, binURL)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(ed25519.Sign(ed25519.NewKeyFromSeed(semente), msg)), nil
}

// ChavePublica deriva a chave pública (base64 padrão) de uma semente.
func ChavePublica(semente []byte) (string, error) {
	if len(semente) != ed25519.SeedSize {
		return "", fmt.Errorf("semente com %d bytes, esperado %d", len(semente), ed25519.SeedSize)
	}
	pub := ed25519.NewKeyFromSeed(semente).Public().(ed25519.PublicKey)
	return base64.StdEncoding.EncodeToString(pub), nil
}

// Verificar aceita a assinatura se QUALQUER chave confiável a validar. Lista vazia recusa tudo
// (fail-closed): um binário sem chave embutida nunca instala nada.
func Verificar(chaves []ed25519.PublicKey, version, sha256Hex, binURL, sigB64 string) error {
	if len(chaves) == 0 {
		return fmt.Errorf("%w: nenhuma chave confiável embutida", ErrAssinatura)
	}
	if sigB64 == "" {
		return fmt.Errorf("%w: manifest sem o campo sig", ErrAssinatura)
	}
	sig, err := decodificarCanonico(sigB64, ed25519.SignatureSize)
	if err != nil {
		return fmt.Errorf("%w: sig: %v", ErrAssinatura, err)
	}
	msg, err := Mensagem(version, sha256Hex, binURL)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrAssinatura, err)
	}
	for _, k := range chaves {
		if len(k) == ed25519.PublicKeySize && ed25519.Verify(k, msg, sig) {
			return nil
		}
	}
	return fmt.Errorf("%w: nenhuma chave confiável confere a assinatura", ErrAssinatura)
}

// DecodificarChaves converte chaves públicas em base64 padrão. Qualquer uma inválida ou repetida
// é erro — uma lista meio-válida esconderia uma chave que nunca confere.
func DecodificarChaves(b64 []string) ([]ed25519.PublicKey, error) {
	vistas := map[string]bool{}
	out := make([]ed25519.PublicKey, 0, len(b64))
	for i, s := range b64 {
		k, err := decodificarCanonico(s, ed25519.PublicKeySize)
		if err != nil {
			return nil, fmt.Errorf("chave confiável #%d: %v", i, err)
		}
		// Repetida pelos BYTES: duas grafias da mesma chave não podem parecer CI + recuperação.
		if vistas[string(k)] {
			return nil, fmt.Errorf("chave confiável #%d repetida", i)
		}
		vistas[string(k)] = true
		out = append(out, ed25519.PublicKey(k))
	}
	return out, nil
}

// decodificarCanonico exige base64 padrão na grafia ÚNICA dos bytes (o Strict() do Go ainda ignora
// CR/LF — sem isto, a mesma assinatura teria várias grafias) e o tamanho exato.
func decodificarCanonico(s string, tamanho int) ([]byte, error) {
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || len(b) != tamanho || base64.StdEncoding.EncodeToString(b) != s {
		return nil, fmt.Errorf("não é base64 canônico de %d bytes", tamanho)
	}
	return b, nil
}

// Confiaveis devolve as chaves de produção embutidas (chaves.go).
func Confiaveis() ([]ed25519.PublicKey, error) {
	return DecodificarChaves(ChavesProducao)
}

// DecodificarSemente lê uma semente em base64 padrão (o formato do secret e do arquivo de
// recuperação), tolerando espaço/quebra de linha nas pontas.
func DecodificarSemente(b64 string) ([]byte, error) {
	s, err := base64.StdEncoding.Strict().DecodeString(strings.TrimSpace(b64))
	if err != nil || len(s) != ed25519.SeedSize {
		return nil, fmt.Errorf("semente não é base64 de %d bytes", ed25519.SeedSize)
	}
	return s, nil
}
