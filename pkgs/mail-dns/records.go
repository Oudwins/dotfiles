package main

import (
	"fmt"
	"regexp"
	"strings"
)

// Record is a DNS record: one the spec wants (with Match) or one in a zone (with ID).
type Record struct {
	ID       string `json:"id,omitempty"`
	Name     string `json:"name"`
	Type     string `json:"type"`
	Content  string `json:"content"`
	Priority *int   `json:"priority,omitempty"`
	// The content prefix that marks a record at this name and type as the spec's.
	Match string `json:"match,omitempty"`
	// Where a DKIM record's private key is; resolveDKIM fills in Content from it.
	DKIM *DKIMSource `json:"dkim,omitempty"`
}

var (
	txtChunk  = regexp.MustCompile(`"((?:[^"\\]|\\.)*)"`)
	txtEscape = regexp.MustCompile(`\\(.)`)
)

// txtValue is TXT data as one string: DNS and Cloudflare quote it, maybe in chunks.
func txtValue(content string) string {
	content = strings.TrimSpace(content)
	if !strings.HasPrefix(content, `"`) {
		return content
	}
	var value strings.Builder
	for _, chunk := range txtChunk.FindAllStringSubmatch(content, -1) {
		value.WriteString(txtEscape.ReplaceAllString(chunk[1], "${1}"))
	}
	return value.String()
}

// txtContent is TXT data for Cloudflare: quoted strings of at most 255 characters.
func txtContent(value string) string {
	var chunks []string
	for start := 0; start < len(value); start += 255 {
		chunks = append(chunks, `"`+value[start:min(start+255, len(value))]+`"`)
	}
	return strings.Join(chunks, " ")
}

// value is a record's data, comparable between the spec, Cloudflare and DNS.
func value(record Record) string {
	if record.Type == "TXT" {
		return txtValue(record.Content)
	}
	return strings.ToLower(strings.TrimRight(record.Content, "."))
}

func owns(want, record Record) bool {
	return record.Name == want.Name && record.Type == want.Type && strings.HasPrefix(value(record), want.Match)
}

func same(want, record Record) bool {
	if value(record) != value(want) || (record.Priority == nil) != (want.Priority == nil) {
		return false
	}
	return record.Priority == nil || *record.Priority == *want.Priority
}

// Change is "create" (New), "update" (Old becomes New) or "delete" (Old).
type Change struct {
	Action   string
	Old, New Record
}

// plan is the changes that make existing hold desired, touching only owned
// records. A second owned record (two SPF records, say) is deleted.
func plan(desired, existing []Record) []Change {
	var changes []Change
	for _, want := range desired {
		var owned, matching []Record
		for _, record := range existing {
			if owns(want, record) {
				owned = append(owned, record)
				if same(want, record) {
					matching = append(matching, record)
				}
			}
		}
		if len(owned) == 0 {
			changes = append(changes, Change{Action: "create", New: want})
			continue
		}
		keep := owned[0]
		if len(matching) > 0 {
			keep = matching[0]
		} else {
			changes = append(changes, Change{Action: "update", Old: keep, New: want})
		}
		for _, record := range owned {
			if record.ID != keep.ID {
				changes = append(changes, Change{Action: "delete", Old: record})
			}
		}
	}
	return changes
}

func show(record Record) string {
	priority := ""
	if record.Priority != nil {
		priority = fmt.Sprintf("%d ", *record.Priority)
	}
	return fmt.Sprintf("%s %s %s%s", record.Type, record.Name, priority, value(record))
}

func describe(change Change) string {
	switch change.Action {
	case "create":
		return "+ create " + show(change.New)
	case "update":
		return "~ update " + show(change.Old) + "\n           -> " + value(change.New)
	default:
		return "- delete " + show(change.Old)
	}
}
