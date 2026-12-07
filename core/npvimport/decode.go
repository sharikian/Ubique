package npvimport

import (
	"errors"
	"path/filepath"
	"regexp"
	"strings"
)

var (
	ErrPasswordRequired = errors.New("npv: password required")
	ErrInvalidPassword  = errors.New("npv: password did not unlock the file")
	ErrUnsupported      = errors.New("npv: this file variant is unsupported")
	ErrNoProfiles       = errors.New("npv: no importable profiles found")
	ErrInvalidFile      = errors.New("npv: file could not be decoded")
)

const maxFileSize = 64 << 20

var shareLinkPattern = regexp.MustCompile(`(?i)(?:vless|vmess|trojan|ss|ssr|socks|http|https|ssh)://[^\s"'<>]+`)

type Request struct {
	FileName string
	Data     []byte
	Password string
}

type Result struct {
	Text     string
	FileName string
	Echo     bool
}

func OutputName(fileName, extension string) string {
	return strings.TrimSuffix(filepath.Base(fileName), extension) + ".txt"
}

// Decode adapts Pantegnos' NPVT and NPVS decoders to return only share links.
// Decoder diagnostics and recovered key material are deliberately discarded.
func Decode(data []byte, extension, password string) ([]string, error) {
	extension = strings.ToLower(strings.TrimSpace(extension))
	if !strings.HasPrefix(extension, ".") {
		extension = "." + extension
	}
	if len(data) == 0 || len(data) > maxFileSize {
		return nil, ErrInvalidFile
	}

	req := Request{Data: data, FileName: "import" + extension, Password: password}
	var result Result
	switch extension {
	case ".npvt":
		var err error
		result, err = decryptNPVT(req)
		if err != nil {
			return nil, ErrInvalidFile
		}
	case ".npvs":
		if marker := npvLegacyMarkerOf(data); marker != "" {
			return nil, ErrUnsupported
		}
		needsPassword, recipientKeyRequired, valid := npvsPasswordPolicy(data)
		if !valid {
			return nil, ErrInvalidFile
		}
		if recipientKeyRequired {
			return nil, ErrUnsupported
		}
		if needsPassword && password == "" {
			return nil, ErrPasswordRequired
		}
		var err error
		result, err = decryptNPVS(req)
		if err != nil {
			if needsPassword {
				return nil, ErrInvalidPassword
			}
			return nil, ErrInvalidFile
		}
	default:
		return nil, ErrUnsupported
	}

	links := extractShareLinks(result.Text)
	if len(links) == 0 {
		return nil, ErrNoProfiles
	}
	return links, nil
}

func npvsPasswordPolicy(data []byte) (needsPassword, recipientKeyRequired, valid bool) {
	if isNpvOpenEnvelope(data) {
		return false, false, true
	}
	if env, err := parseNpvGen2Envelope(data); err == nil {
		return env.needsPassphrase(), env.method == npvGen2MethodRecipient, true
	}
	if env, err := parseNpvVEnvelope(data); err == nil {
		return env.needsPassphrase(), false, true
	}
	return false, false, false
}

func extractShareLinks(text string) []string {
	seen := make(map[string]struct{})
	links := make([]string, 0)
	for _, link := range shareLinkPattern.FindAllString(text, -1) {
		link = strings.TrimRight(link, ",;)]}")
		if _, exists := seen[link]; exists {
			continue
		}
		seen[link] = struct{}{}
		links = append(links, link)
	}
	return links
}
