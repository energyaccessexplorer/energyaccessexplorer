// Builds Supabase Auth's email templates from mail-templates/: one body per
// email (<type>.html, [[key]] marks a string) and strings.csv, one column per
// locale, the first being the fallback. Auth holds a single template per email,
// so each output carries every locale and picks one from the user's
// user_metadata.locale when Auth renders it.
//
// Every output is rendered with html/template, the package Auth renders with,
// for each locale and for missing or malformed metadata: a template that fails
// here would fail to send.
//
//	go run mail-templates.go <source dir> <output dir>
//
// Writes auth.json (the Management API's auth config fields), templates/
// (bodies for a self-hosted Auth) and preview/ (each email rendered per locale).
package main

import (
	"bytes"
	"encoding/csv"
	"encoding/json"
	"fmt"
	"html/template"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// Auth's names for the emails a template may be written for.
var emails = []string{"confirmation", "recovery", "invite", "magic_link", "email_change", "reauthentication"}

var (
	marker = regexp.MustCompile(`\[\[\s*([a-z0-9_.]+)\s*\]\]`)
	action = regexp.MustCompile(`{{.*?}}`)
)

type table struct {
	locales []string
	strings map[string]map[string]string
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "mail-templates: "+format+"\n", args...)
	os.Exit(1)
}

func readTable(path string) table {
	f, err := os.Open(path)
	if err != nil {
		fail("%v", err)
	}
	defer f.Close()

	rows, err := csv.NewReader(f).ReadAll()
	if err != nil {
		fail("%s: %v", path, err)
	}
	if len(rows) < 2 || rows[0][0] != "key" || len(rows[0]) < 2 {
		fail("%s: want a key,<locale>... header and at least one string", path)
	}

	t := table{locales: rows[0][1:], strings: map[string]map[string]string{}}
	for _, row := range rows[1:] {
		key := row[0]
		if _, dup := t.strings[key]; dup {
			fail("%s: %s appears twice", path, key)
		}
		t.strings[key] = map[string]string{}
		for i, l := range t.locales {
			v := strings.TrimSpace(row[i+1])
			if v == "" {
				fail("%s: %s has no %s text", path, key, l)
			}
			t.strings[key][l] = v
		}
		// A translation must carry exactly the source's placeholders.
		want := actions(t.strings[key][t.locales[0]])
		for _, l := range t.locales[1:] {
			if got := actions(t.strings[key][l]); !slices.Equal(got, want) {
				fail("%s: %s [%s] has %v, %s has %v", path, key, l, got, t.locales[0], want)
			}
		}
	}
	return t
}

func actions(s string) []string {
	a := action.FindAllString(s, -1)
	slices.Sort(a)
	return a
}

func (t table) get(key, locale string) string {
	s, ok := t.strings[key]
	if !ok {
		fail("strings.csv has no %s", key)
	}
	return s[locale]
}

// selector sets $locale to the user's locale when it is one of ours, and to
// the fallback otherwise: metadata is user-writable and may hold anything.
func (t table) selector() string {
	var known []string
	for _, l := range t.locales[1:] {
		known = append(known, fmt.Sprintf("(eq $l %q)", l))
	}
	cond := known[0]
	if len(known) > 1 {
		cond = "or " + strings.Join(known, " ")
	}
	return fmt.Sprintf(`{{- $locale := %q -}}{{- with .Data.locale -}}{{- $l := printf "%%v" . -}}{{- if %s -}}{{- $locale = $l -}}{{- end -}}{{- end -}}`,
		t.locales[0], cond)
}

// branches picks one of per-locale texts, the fallback last.
func (t table) branches(text func(locale string) string) string {
	var b strings.Builder
	for i, l := range t.locales[1:] {
		if i == 0 {
			fmt.Fprintf(&b, `{{- if eq $locale %q -}}`, l)
		} else {
			fmt.Fprintf(&b, `{{- else if eq $locale %q -}}`, l)
		}
		b.WriteString(text(l))
	}
	b.WriteString(`{{- else -}}`)
	b.WriteString(text(t.locales[0]))
	b.WriteString(`{{- end -}}`)
	return b.String()
}

func (t table) fill(body, locale string, used map[string]bool) string {
	return marker.ReplaceAllStringFunc(body, func(m string) string {
		key := marker.FindStringSubmatch(m)[1]
		used[key] = true
		return t.get(key, locale)
	})
}

// sample is the data Auth renders an email with.
func sample(locale any, set bool) map[string]any {
	data := map[string]any{}
	if set {
		data["locale"] = locale
	}
	return map[string]any{
		"SiteURL":         "https://test.energyaccessexplorer.org",
		"ConfirmationURL": "https://example.supabase.co/auth/v1/verify?token=pkce_0123&type=signup&redirect_to=https://test.energyaccessexplorer.org/",
		"Email":           "user@example.org",
		"NewEmail":        "new@example.org",
		"Token":           "12345678",
		"TokenHash":       "0123abcd",
		"RedirectTo":      "https://test.energyaccessexplorer.org/login/password-reset/",
		"Data":            data,
	}
}

func render(name, src string, data map[string]any) string {
	tpl, err := template.New(name).Parse(src)
	if err != nil {
		fail("%s: %v", name, err)
	}
	var buf bytes.Buffer
	if err := tpl.Execute(&buf, data); err != nil {
		fail("%s: %v", name, err)
	}
	return buf.String()
}

func main() {
	if len(os.Args) != 3 {
		fail("usage: mail-templates <source dir> <output dir>")
	}
	src, out := os.Args[1], os.Args[2]

	t := readTable(filepath.Join(src, "strings.csv"))
	used := map[string]bool{}
	config := map[string]string{}

	for _, d := range []string{"templates", "preview"} {
		if err := os.MkdirAll(filepath.Join(out, d), 0o755); err != nil {
			fail("%v", err)
		}
	}

	for _, email := range emails {
		raw, err := os.ReadFile(filepath.Join(src, email+".html"))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			fail("%v", err)
		}
		body := strings.TrimSpace(string(raw))

		subjectKey := email + ".subject"
		used[subjectKey] = true

		subject := t.selector() + t.branches(func(l string) string { return t.get(subjectKey, l) })
		content := t.selector() + "\n" + t.branches(func(l string) string {
			return fmt.Sprintf("\n<div lang=%q>\n%s\n</div>\n", l, t.fill(body, l, used))
		}) + "\n"

		cases := []struct {
			name   string
			data   map[string]any
			locale string
		}{
			{"no metadata", sample(nil, false), t.locales[0]},
			{"null locale", sample(nil, true), t.locales[0]},
			{"unknown locale", sample("es", true), t.locales[0]},
			{"numeric locale", sample(7, true), t.locales[0]},
		}
		for _, l := range t.locales {
			cases = append(cases, struct {
				name   string
				data   map[string]any
				locale string
			}{l, sample(l, true), l})
		}

		for _, c := range cases {
			gotSubject := render(email+" subject", subject, c.data)
			wantSubject := render(email+" subject", t.get(subjectKey, c.locale), c.data)
			if gotSubject != wantSubject {
				fail("%s subject (%s): got %q, want %q", email, c.name, gotSubject, wantSubject)
			}

			html := render(email, content, c.data)
			if !strings.Contains(html, fmt.Sprintf(`<div lang=%q>`, c.locale)) {
				fail("%s (%s): not rendered in %s", email, c.name, c.locale)
			}
			if strings.Contains(html, "[[") {
				fail("%s (%s): unfilled marker", email, c.name)
			}
			if c.name == c.locale {
				page := fmt.Sprintf("<!doctype html>\n<meta charset=\"utf-8\">\n<title>%s</title>\n%s", template.HTMLEscapeString(gotSubject), html)
				if err := os.WriteFile(filepath.Join(out, "preview", email+"."+c.locale+".html"), []byte(page), 0o644); err != nil {
					fail("%v", err)
				}
			}
		}

		if err := os.WriteFile(filepath.Join(out, "templates", email+".html"), []byte(content), 0o644); err != nil {
			fail("%v", err)
		}
		config["mailer_subjects_"+email] = subject
		config["mailer_templates_"+email+"_content"] = content
	}

	for key := range t.strings {
		if !used[key] {
			fail("strings.csv: %s is not used by any email", key)
		}
	}

	var j bytes.Buffer
	enc := json.NewEncoder(&j)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(config); err != nil {
		fail("%v", err)
	}
	if err := os.WriteFile(filepath.Join(out, "auth.json"), j.Bytes(), 0o644); err != nil {
		fail("%v", err)
	}
}
