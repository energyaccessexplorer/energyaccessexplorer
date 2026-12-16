package main

import (
	"encoding/csv"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"strings"
)

func main() {
	var (
		translationsPath = flag.String("translations", "locales/translations.csv", "Path to translations CSV")
		unitsPath        = flag.String("units", "locales/units.csv", "Path to units CSV")
		outputPath       = flag.String("output", "locales/translations.js.tmp", "Path to output JS file")
		include          = flag.String("include", "", "Comma-separated key prefixes to include")
		exclude          = flag.String("exclude", "", "Comma-separated key prefixes to exclude")
		format           = flag.String("format", "js", "Output format: js or esm")
	)
	flag.Parse()

	if *format != "js" && *format != "esm" {
		log.Fatalf("Invalid output format %q", *format)
	}

	translations, err := readLocaleCSV(*translationsPath)
	if err != nil {
		log.Fatalf("Failed to read translations: %v", err)
	}

	units, err := readLocaleCSV(*unitsPath)
	if err != nil {
		log.Fatalf("Failed to read units: %v", err)
	}

	includes := prefixes(*include)
	excludes := prefixes(*exclude)
	filterLocales(translations, includes, excludes)
	filterLocales(units, includes, excludes)

	if err := writeOutput(*outputPath, *format, translations, units); err != nil {
		log.Fatalf("Failed to write output: %v", err)
	}
}

// readLocaleCSV reads a CSV whose first column is the key and whose remaining
// columns are named by locale code in the header row (e.g. key,en,fr,zh).
// Every non-empty cell becomes entry[locale]; empty cells are omitted.
func readLocaleCSV(path string) (map[string]map[string]string, error) {
	header, rows, err := readCSV(path)
	if err != nil {
		return nil, err
	}

	english := -1
	for i, locale := range header {
		if locale == "en" {
			english = i
			break
		}
	}

	result := make(map[string]map[string]string, len(rows))
	for i, row := range rows {
		if len(row) == 0 || row[0] == "" {
			return nil, fmt.Errorf("%s row %d: empty key", path, i+2)
		}
		key := row[0]
		if _, exists := result[key]; exists {
			return nil, fmt.Errorf("%s row %d: duplicate key %q", path, i+2, key)
		}
		if english >= 0 && (english >= len(row) || row[english] == "") {
			return nil, fmt.Errorf("%s row %d: empty en cell for key %q", path, i+2, key)
		}

		entry := make(map[string]string, len(header)-1)
		for i, locale := range header[1:] {
			if i+1 < len(row) && row[i+1] != "" {
				entry[locale] = row[i+1]
			}
		}
		result[key] = entry
	}
	return result, nil
}

func readCSV(path string) ([]string, [][]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer f.Close()

	r := csv.NewReader(f)
	header, err := r.Read()
	if err != nil {
		return nil, nil, fmt.Errorf("reading header: %w", err)
	}

	var rows [][]string
	for {
		row, err := r.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, nil, err
		}
		rows = append(rows, row)
	}
	return header, rows, nil
}

func prefixes(value string) []string {
	var result []string
	for _, prefix := range strings.Split(value, ",") {
		if prefix = strings.TrimSpace(prefix); prefix != "" {
			result = append(result, prefix)
		}
	}
	return result
}

func filterLocales(entries map[string]map[string]string, include, exclude []string) {
	for key := range entries {
		included := len(include) == 0
		for _, prefix := range include {
			if strings.HasPrefix(key, prefix) {
				included = true
				break
			}
		}
		for _, prefix := range exclude {
			if strings.HasPrefix(key, prefix) {
				included = false
				break
			}
		}
		if !included {
			delete(entries, key)
		}
	}
}

func writeOutput(path, format string, translations, units map[string]map[string]string) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()

	tJSON, err := json.MarshalIndent(translations, "", "  ")
	if err != nil {
		return err
	}
	uJSON, err := json.MarshalIndent(units, "", "  ")
	if err != nil {
		return err
	}

	if format == "esm" {
		fmt.Fprintf(f, "export const translations = %s;\n", tJSON)
		fmt.Fprintf(f, "export const units = %s;\n", uJSON)
	} else {
		fmt.Fprintf(f, "EAE['translations'] = %s;\n", tJSON)
		fmt.Fprintf(f, "EAE['units'] = %s;\n", uJSON)
	}

	return nil
}
