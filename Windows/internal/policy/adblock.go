package policy

import (
	_ "embed"
	"strings"
)

//go:embed builtin-ads.txt
var builtinAdsList string

// BlockVerdict describes the outcome of checking a domain against AdBlockEngine.
type BlockVerdict struct {
	Blocked bool   `json:"blocked"`
	Rule    string `json:"rule,omitempty"`
}

type trieNode struct {
	children map[string]*trieNode
	rule     string
}

type domainTrie struct {
	root *trieNode
}

func newDomainTrie() *domainTrie {
	return &domainTrie{root: &trieNode{children: make(map[string]*trieNode)}}
}

func (t *domainTrie) insert(domain, rawRule string) {
	domain = strings.ToLower(strings.Trim(strings.TrimSpace(domain), "."))
	if domain == "" {
		return
	}
	labels := strings.Split(domain, ".")
	node := t.root
	for i := len(labels) - 1; i >= 0; i-- {
		lbl := labels[i]
		if lbl == "" {
			continue
		}
		next := node.children[lbl]
		if next == nil {
			next = &trieNode{children: make(map[string]*trieNode)}
			node.children[lbl] = next
		}
		node = next
	}
	if node.rule == "" {
		node.rule = rawRule
	}
}

func (t *domainTrie) match(domain string) (string, bool) {
	domain = strings.ToLower(strings.Trim(strings.TrimSpace(domain), "."))
	if domain == "" {
		return "", false
	}
	labels := strings.Split(domain, ".")
	node := t.root
	for i := len(labels) - 1; i >= 0; i-- {
		next := node.children[labels[i]]
		if next == nil {
			return "", false
		}
		node = next
		if node.rule != "" {
			return node.rule, true
		}
	}
	return "", false
}

// AdBlockEngine implements an ABP-subset + hosts domain blocker using reversed-label Tries.
type AdBlockEngine struct {
	enabled         bool
	blockTrie       *domainTrie
	allowTrie       *domainTrie
	thirdPartyTrie  *domainTrie
	ruleCount       int
}

func NewAdBlockEngine(enabled bool, useBuiltin bool, customRules []string, allowList []string) *AdBlockEngine {
	eng := &AdBlockEngine{
		enabled:        enabled,
		blockTrie:      newDomainTrie(),
		allowTrie:      newDomainTrie(),
		thirdPartyTrie: newDomainTrie(),
	}
	if useBuiltin {
		eng.LoadText(builtinAdsList)
	}
	for _, r := range customRules {
		eng.AddLine(r)
	}
	for _, dom := range allowList {
		dom = strings.TrimSpace(dom)
		if dom != "" {
			eng.allowTrie.insert(dom, "@@||"+dom+"^")
		}
	}
	return eng
}

func (e *AdBlockEngine) LoadText(text string) {
	for _, line := range strings.Split(text, "\n") {
		e.AddLine(line)
	}
}

func (e *AdBlockEngine) AddLine(line string) {
	raw := strings.TrimSpace(line)
	if raw == "" || strings.HasPrefix(raw, "!") || strings.HasPrefix(raw, "#") || strings.HasPrefix(raw, "[") {
		return
	}
	// Cosmetic rules (##) are ignored at DNS/proxy layer.
	if strings.Contains(raw, "##") || strings.Contains(raw, "#@#") {
		return
	}

	// Exception rule: @@||domain^
	if strings.HasPrefix(raw, "@@") {
		dom := extractABPDomain(strings.TrimPrefix(raw, "@@"))
		if dom != "" {
			e.allowTrie.insert(dom, raw)
			e.ruleCount++
		}
		return
	}

	// Hosts format: 0.0.0.0 example.com or 127.0.0.1 example.com
	fields := strings.Fields(raw)
	if len(fields) >= 2 && (fields[0] == "0.0.0.0" || fields[0] == "127.0.0.1" || fields[0] == "::" || fields[0] == "::1") {
		dom := fields[1]
		if dom != "localhost" && dom != "localhost.localdomain" && !strings.HasPrefix(dom, "#") {
			e.blockTrie.insert(dom, raw)
			e.ruleCount++
		}
		return
	}

	thirdPartyOnly := false
	body := raw
	if idx := strings.IndexByte(raw, '$'); idx >= 0 {
		opts := strings.ToLower(raw[idx+1:])
		body = raw[:idx]
		if strings.Contains(opts, "third-party") && !strings.Contains(opts, "~third-party") {
			thirdPartyOnly = true
		}
	}
	dom := extractABPDomain(body)
	if dom == "" {
		return
	}
	if thirdPartyOnly {
		e.thirdPartyTrie.insert(dom, raw)
	} else {
		e.blockTrie.insert(dom, raw)
	}
	e.ruleCount++
}

func extractABPDomain(s string) string {
	s = strings.TrimSpace(s)
	if strings.HasPrefix(s, "||") {
		s = strings.TrimPrefix(s, "||")
	} else if strings.HasPrefix(s, "|http://") {
		s = strings.TrimPrefix(s, "|http://")
	} else if strings.HasPrefix(s, "|https://") {
		s = strings.TrimPrefix(s, "|https://")
	}
	// Trim trailing ^ or path
	for i, r := range s {
		if r == '^' || r == '/' || r == ':' || r == '*' || r == '?' {
			s = s[:i]
			break
		}
	}
	s = strings.ToLower(strings.Trim(s, "."))
	if s == "" || !strings.Contains(s, ".") {
		return ""
	}
	return s
}

func (e *AdBlockEngine) Check(domain string, thirdParty bool) BlockVerdict {
	if !e.enabled {
		return BlockVerdict{}
	}
	if _, allowed := e.allowTrie.match(domain); allowed {
		return BlockVerdict{Blocked: false}
	}
	if rule, ok := e.blockTrie.match(domain); ok {
		return BlockVerdict{Blocked: true, Rule: rule}
	}
	if thirdParty {
		if rule, ok := e.thirdPartyTrie.match(domain); ok {
			return BlockVerdict{Blocked: true, Rule: rule}
		}
	}
	return BlockVerdict{}
}

func (e *AdBlockEngine) RuleCount() int { return e.ruleCount }
func (e *AdBlockEngine) Enabled() bool  { return e.enabled }
