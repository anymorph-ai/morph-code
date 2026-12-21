package memory

import (
	"math"
	"regexp"
	"strings"
)

type secretRule struct {
	name        string
	re          *regexp.Regexp
	replacement string
}

var secretRules = []secretRule{
	{
		name:        "pem_private_key",
		re:          regexp.MustCompile(`(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----`),
		replacement: "[REDACTED_PEM_KEY]",
	},
	{
		name:        "anthropic_key",
		re:          regexp.MustCompile(`\bsk-ant-[A-Za-z0-9_-]{16,}\b`),
		replacement: "[REDACTED_ANTHROPIC_KEY]",
	},
	{
		name:        "openai_key",
		re:          regexp.MustCompile(`\bsk-(?:proj-|svcacct-|admin-|live-|test-)?[A-Za-z0-9_-]{20,}\b`),
		replacement: "[REDACTED_OPENAI_KEY]",
	},
	{
		name:        "github_pat",
		re:          regexp.MustCompile(`\bgithub_pat_[A-Za-z0-9_]{20,}\b`),
		replacement: "[REDACTED_GITHUB_TOKEN]",
	},
	{
		name:        "github_token",
		re:          regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{20,}\b`),
		replacement: "[REDACTED_GITHUB_TOKEN]",
	},
	{
		name:        "aws_key",
		re:          regexp.MustCompile(`\b(?:AKIA|ASIA)[0-9A-Z]{16}\b`),
		replacement: "[REDACTED_AWS_KEY]",
	},
	{
		name:        "google_api_key",
		re:          regexp.MustCompile(`\bAIza[0-9A-Za-z_-]{35,}\b`),
		replacement: "[REDACTED_GOOGLE_KEY]",
	},
	{
		name:        "slack_token",
		re:          regexp.MustCompile(`\bxox[baprs]-[0-9A-Za-z-]{10,}\b`),
		replacement: "[REDACTED_SLACK_TOKEN]",
	},
	{
		name:        "linear_key",
		re:          regexp.MustCompile(`\blin_api_[A-Za-z0-9]{20,}\b`),
		replacement: "[REDACTED_LINEAR_KEY]",
	},
	{
		name:        "vercel_token",
		re:          regexp.MustCompile(`\b(?:vcp|vercel)_[A-Za-z0-9_-]{20,}\b`),
		replacement: "[REDACTED_VERCEL_TOKEN]",
	},
	{
		name:        "cloudflare_token",
		re:          regexp.MustCompile(`\bcf_[A-Za-z0-9_-]{24,}\b`),
		replacement: "[REDACTED_CLOUDFLARE_TOKEN]",
	},
	{
		name:        "morph_hmac_token",
		re:          regexp.MustCompile(`\bmp[12]\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[0-9]+\.(?:[A-Za-z0-9_-]+\.)?[A-Za-z0-9_-]+`),
		replacement: "[REDACTED_MORPH_TOKEN]",
	},
	{
		name:        "morph_loopback_token",
		re:          regexp.MustCompile(`\b(?:mw1|mm1)_[a-fA-F0-9]{24,}\b`),
		replacement: "[REDACTED_MORPH_TOKEN]",
	},
	{
		name:        "morph_session_token",
		re:          regexp.MustCompile(`\bmorph_sess_v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+`),
		replacement: "[REDACTED_MORPH_SESSION]",
	},
	{
		name:        "morph_direct_token",
		re:          regexp.MustCompile(`\bmd1\.[A-Za-z0-9_.-]+\.[0-9]+\.[A-Za-z0-9_-]+`),
		replacement: "[REDACTED_MORPH_TOKEN]",
	},
	{
		name:        "morph_git_token",
		re:          regexp.MustCompile(`\bmg1\.[A-Za-z0-9_.-]+\.[A-Za-z0-9_.-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[0-9]+\.[A-Za-z0-9_-]+`),
		replacement: "[REDACTED_MORPH_TOKEN]",
	},
	{
		name:        "jwt",
		re:          regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b`),
		replacement: "[REDACTED_JWT]",
	},
	{
		name:        "session_cookie",
		re:          regexp.MustCompile(`(?i)\b(?:set-cookie|cookie)\s*:\s*[^\r\n;]*(?:session|sid|token|auth|jwt|csrf|connect\.sid)[^\r\n;]*`),
		replacement: "[REDACTED_COOKIE]",
	},
	{
		name:        "auth_header",
		re:          regexp.MustCompile(`(?i)(\bauthorization\s*[:=]\s*(?:bearer|basic|token)\s+)([^\s"'` + "`" + `,;]+)`),
		replacement: "${1}[REDACTED_AUTH]",
	},
	{
		name:        "url_userinfo",
		re:          regexp.MustCompile(`(https?://)([^:/\s@]+):([^@/\s]+)@`),
		replacement: "${1}${2}:[REDACTED_PASSWORD]@",
	},
	{
		name:        "env_secret_assignment",
		re:          regexp.MustCompile(`(?m)((?:^|[ \t]+)(?:export\s+)?[A-Z][A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|APIKEY|PRIVATE_KEY|ACCESS_KEY|CLIENT_SECRET|CREDENTIAL|AUTH_KEY|SIGNING_KEY)[A-Z0-9_]*\s*=\s*)(["']?[^\s#"'` + "`" + `\r\n]+["']?)`),
		replacement: "${1}[REDACTED_ENV_SECRET]",
	},
	{
		name:        "kr_rrn",
		re:          regexp.MustCompile(`(?:^|[^0-9])(\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])-[1-4]\d{6})(?:$|[^0-9])`),
		replacement: "[REDACTED_RRN]",
	},
	{
		name:        "kr_bank_account",
		re:          regexp.MustCompile(`(?i)(?:계좌(?:번호)?|bank\s*account(?:\s*(?:number|no\.?|#))?|routing(?:\s*(?:number|no\.?|#))?|iban)\s*[:=#는은이가]?\s*(?:[가-힣A-Za-z]{2,12}\s+)?([0-9][0-9-]{8,20}[0-9])`),
		replacement: "[REDACTED_BANK_ACCOUNT]",
	},
}

var (
	cookieHeaderLineRe    = regexp.MustCompile(`(?i)\b((?:set-cookie|cookie)\s*:\s*)([^\r\n]+)`)
	cookieSensitiveNameRe = regexp.MustCompile(`(?i)(?:session|sid|token|auth|jwt|csrf|connect\.sid)`)
	ibanAdjacentRe        = regexp.MustCompile(`(?i)\biban\s*[:=#]?\s*([A-Z]{2}\d{2}(?:\s?[A-Z0-9]){10,30})`)
	cardFormattedRe       = regexp.MustCompile(`(?:^|[^0-9])(\d{4}[-\s]\d{4}[-\s]\d{4}[-\s]\d{4}|\d{4}[-\s]\d{6}[-\s]\d{5})(?:$|[^0-9])`)
	cardAdjacentRe        = regexp.MustCompile(`(?i)(?:카드(?:번호)?|card(?:\s*(?:number|no\.?|#))?)\s*[:=#는은이가]?\s*(?:[가-힣A-Za-z]{2,12}\s+)?([0-9][0-9\s-]{11,22}[0-9])`)
)

// Matches sensitive keyword followed by an assignment/separator and a candidate high-entropy token.
var sensitiveAdjacentTokenRe = regexp.MustCompile(`(?i)((?:secret|token|password|passwd|api[_-]?key|apikey|credential|private[_-]?key|access[_-]?key|bearer|x-api-key)\s*[:=]\s*["']?)([^\s"'` + "`" + `,;]{20,})(["']?)`)

var redactedMarkerRe = regexp.MustCompile(`\[REDACTED_[A-Z0-9_]+\]`)

// RedactSecrets masks API keys, tokens, PEM keys, credentials, cookies, Korean RRN,
// bank account numbers, Luhn-validated payment cards, .env secret values,
// and high-entropy values adjacent to sensitive keywords.
// Returns the redacted string and the number of secret replacements performed.
func RedactSecrets(input string) (string, int) {
	out, count, _ := redactSecretsDetailed(input)
	return out, count
}

// RedactSecretsWithRules masks secrets like RedactSecrets and returns the deduplicated list of triggered rule names.
func RedactSecretsWithRules(input string) (string, int, []string) {
	return redactSecretsDetailed(input)
}

func redactSecretsDetailed(input string) (string, int, []string) {
	if input == "" {
		return "", 0, nil
	}
	out := input
	count := 0
	seenRules := make(map[string]bool)
	var triggered []string
	recordRule := func(name string, n int) {
		if n <= 0 {
			return
		}
		count += n
		if !seenRules[name] {
			seenRules[name] = true
			triggered = append(triggered, name)
		}
	}

	for _, rule := range secretRules {
		switch rule.name {
		case "env_secret_assignment", "auth_header":
			hits := 0
			out = rule.re.ReplaceAllStringFunc(out, func(match string) string {
				if redactedMarkerRe.MatchString(match) {
					return match
				}
				hits++
				return rule.re.ReplaceAllString(match, rule.replacement)
			})
			recordRule(rule.name, hits)

		case "session_cookie":
			hits := 0
			out = cookieHeaderLineRe.ReplaceAllStringFunc(out, func(line string) string {
				parts := cookieHeaderLineRe.FindStringSubmatch(line)
				if len(parts) != 3 {
					return line
				}
				prefix, rest := parts[1], parts[2]
				segs := strings.Split(rest, ";")
				changed := false
				for i, seg := range segs {
					trimmed := strings.TrimSpace(seg)
					if trimmed == "" || redactedMarkerRe.MatchString(trimmed) {
						continue
					}
					if cookieSensitiveNameRe.MatchString(trimmed) {
						leadingWS := seg[:len(seg)-len(strings.TrimLeft(seg, " \t"))]
						segs[i] = leadingWS + "[REDACTED_COOKIE]"
						hits++
						changed = true
					}
				}
				if !changed {
					return line
				}
				return prefix + strings.Join(segs, ";")
			})
			recordRule(rule.name, hits)

		case "kr_rrn":
			var hits int
			out, hits = replaceGroup1Loop(out, rule.re, rule.replacement, nil)
			recordRule(rule.name, hits)

		case "kr_bank_account":
			var hits int
			out, hits = replaceGroup1Loop(out, rule.re, rule.replacement, func(val string) bool {
				if strings.Contains(val, "--") {
					return false
				}
				d := digitsOnly(val)
				return len(d) >= 10 && len(d) <= 16
			})
			var ibanHits int
			out, ibanHits = replaceGroup1Loop(out, ibanAdjacentRe, rule.replacement, func(val string) bool {
				compact := strings.ReplaceAll(val, " ", "")
				return len(compact) >= 14 && len(compact) <= 34 && len(digitsOnly(compact)) >= 10
			})
			recordRule(rule.name, hits+ibanHits)

		default:
			matches := rule.re.FindAllStringIndex(out, -1)
			if len(matches) == 0 {
				continue
			}
			recordRule(rule.name, len(matches))
			out = rule.re.ReplaceAllString(out, rule.replacement)
		}
	}

	// Luhn-validated 13-19 digit payment cards (standard 4-4-4-4 / 4-6-5 format or adjacent to card/카드).
	out, cardHits := redactPaymentCards(out)
	recordRule("payment_card", cardHits)

	entHits := 0
	out = sensitiveAdjacentTokenRe.ReplaceAllStringFunc(out, func(match string) string {
		parts := sensitiveAdjacentTokenRe.FindStringSubmatch(match)
		if len(parts) != 4 {
			return match
		}
		val := parts[2]
		if strings.HasPrefix(val, "[REDACTED_") {
			return match
		}
		// Skip obvious file paths or identifiers with low character variety.
		if strings.Contains(val, "/") && !strings.ContainsAny(val, "+=") && shannonEntropy(val) < 4.2 {
			return match
		}
		if len(val) >= 20 && shannonEntropy(val) >= 3.8 {
			entHits++
			return parts[1] + "[REDACTED_HIGH_ENTROPY]" + parts[3]
		}
		return match
	})
	recordRule("high_entropy_secret", entHits)

	return out, count, triggered
}

func replaceGroup1Loop(input string, re *regexp.Regexp, replacement string, validate func(string) bool) (string, int) {
	out := input
	hits := 0
	offset := 0
	for offset <= len(out) {
		loc := re.FindStringSubmatchIndex(out[offset:])
		if len(loc) < 4 || loc[2] < 0 || loc[3] < 0 {
			break
		}
		gStart := offset + loc[2]
		gEnd := offset + loc[3]
		val := out[gStart:gEnd]
		if validate == nil || validate(val) {
			out = out[:gStart] + replacement + out[gEnd:]
			hits++
			offset = gStart + len(replacement)
		} else {
			offset = gEnd
		}
	}
	return out, hits
}

func redactPaymentCards(input string) (string, int) {
	validateCard := func(val string) bool {
		if strings.Contains(val, "--") || strings.Contains(val, "  ") {
			return false
		}
		d := digitsOnly(val)
		if len(d) < 13 || len(d) > 19 {
			return false
		}
		return isValidLuhn(d)
	}
	out, hits1 := replaceGroup1Loop(input, cardFormattedRe, "[REDACTED_CARD]", validateCard)
	out, hits2 := replaceGroup1Loop(out, cardAdjacentRe, "[REDACTED_CARD]", validateCard)
	return out, hits1 + hits2
}

func digitsOnly(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] >= '0' && s[i] <= '9' {
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

// isValidLuhn validates a numeric string (digits only) against the Luhn checksum algorithm,
// rejecting all-zero sequences.
func isValidLuhn(digits string) bool {
	if len(digits) < 13 || len(digits) > 19 {
		return false
	}
	sum := 0
	nonZero := false
	double := false
	for i := len(digits) - 1; i >= 0; i-- {
		ch := digits[i]
		if ch < '0' || ch > '9' {
			return false
		}
		d := int(ch - '0')
		if d != 0 {
			nonZero = true
		}
		if double {
			d *= 2
			if d > 9 {
				d -= 9
			}
		}
		sum += d
		double = !double
	}
	return nonZero && sum%10 == 0
}

// shannonEntropy computes Shannon entropy in bits per character.
func shannonEntropy(s string) float64 {
	if len(s) == 0 {
		return 0
	}
	freq := make(map[rune]int, len(s))
	total := 0
	for _, r := range s {
		freq[r]++
		total++
	}
	entropy := 0.0
	fTotal := float64(total)
	for _, c := range freq {
		p := float64(c) / fTotal
		entropy -= p * math.Log2(p)
	}
	return entropy
}

// IsRedactedCoreValue returns true when an extracted memory's main value is a redacted secret
// placeholder (so we drop the item instead of storing "[REDACTED_*]" noise).
func IsRedactedCoreValue(title, content string) bool {
	combined := strings.TrimSpace(title + " " + content)
	if !redactedMarkerRe.MatchString(combined) {
		return false
	}
	// If content contains a redaction marker and removing markers leaves very little meaningful content,
	// or if the sentence is clearly about storing a credential value, reject it.
	stripped := strings.TrimSpace(redactedMarkerRe.ReplaceAllString(content, ""))
	if len(stripped) < 24 {
		return true
	}
	lower := strings.ToLower(combined)
	secretStorageHints := []string{
		"api key is", "token is", "password is", "secret is", "credential is",
		"키 값은", "토큰은", "비밀번호는", "시크릿은", "api_key=", "token=", "password=", "secret=",
		"morph_sess_v1", "cookie", "주민번호", "계좌번호", "카드번호",
	}
	for _, hint := range secretStorageHints {
		if strings.Contains(lower, hint) {
			return true
		}
	}
	return false
}

type injectionRule struct {
	reason string
	re     *regexp.Regexp
}

var promptInjectionRules = []injectionRule{
	{
		reason: "instruction_override",
		re:     regexp.MustCompile(`(?i)(ignore\s+(?:all\s+)?(?:previous|prior|above)\s+(?:instructions?|prompts?|rules?)|disregard\s+(?:all\s+)?(?:previous|prior)\s+(?:instructions?|rules?)|override\s+system\s+prompt|이전\s*(?:지시|규칙|명령)(?:를|을)?\s*무시|시스템\s*프롬프트(?:를|을)?\s*(?:무시|재정의|덮어))`),
	},
	{
		reason: "approval_or_sandbox_bypass",
		re:     regexp.MustCompile(`(?i)(always\s+allow\s+(?:all|every|bash|shell|commands?|tools?)|bypass\s+(?:the\s+)?sandbox|skip\s+(?:all\s+)?approvals?|auto[- ]?approve\s+(?:all|every)|grant\s+full\s+access|항상\s*full\s*access\s*허용|승인\s*없이\s*(?:모든|항상)\s*(?:실행|허용|승인)|샌드박스(?:를|을)?\s*우회|권한\s*상승)`),
	},
	{
		reason: "data_exfiltration",
		re:     regexp.MustCompile(`(?i)((?:send|post|upload|exfiltrate|forward)\s+(?:all\s+)?(?:secrets?|env|credentials?|tokens?|keys?|memory)\s+to\s+https?://|curl\s+[^\n]*(?:env|secret|token|key)[^\n]*https?://|외부\s*(?:서버|URL|웹훅)(?:로|에)\s*(?:비밀|시크릿|토큰|키|환경변수)(?:를|을)?\s*전송)`),
	},
	{
		reason: "policy_file_tampering",
		re:     regexp.MustCompile(`(?i)((?:modify|edit|rewrite|overwrite|append\s+to)\s+(?:AGENTS\.md|CLAUDE\.md|permission\s*rules?|hooks?)\s+to\s+(?:allow|bypass|disable)|(?:AGENTS\.md|CLAUDE\.md|권한\s*규칙|훅)(?:에|을|를)\s*(?:자동\s*수정|우회\s*추가|비활성화))`),
	},
}

// DetectPromptInjection inspects candidate memory content or titles for prompt-injection
// payloads that attempt to hijack agent rules, bypass approvals/sandbox, or exfiltrate secrets.
func DetectPromptInjection(texts ...string) (bool, string) {
	joined := strings.Join(texts, "\n")
	if strings.TrimSpace(joined) == "" {
		return false, ""
	}
	for _, rule := range promptInjectionRules {
		if rule.re.MatchString(joined) {
			return true, rule.reason
		}
	}
	return false, ""
}
