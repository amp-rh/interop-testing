// Package interop provides the OTE-free catalog loader/validator and os/exec runner
// for interop testing of layered products on OpenShift.
package interop

import (
	_ "embed"
	"fmt"
	"os"
	"time"

	"gopkg.in/yaml.v3"
)

//go:embed interop-catalog.yaml
var embeddedCatalog []byte

// Catalog is the top-level structure of the interop catalog YAML.
type Catalog struct {
	Products map[string]Product `yaml:"products"`
}

// Product represents a layered product with its display name and test steps.
type Product struct {
	DisplayName string `yaml:"display_name"`
	Steps       []Step `yaml:"steps"`
}

// Step represents a single test step within a product.
type Step struct {
	Name    string        `yaml:"name"`
	Command []string      `yaml:"command"`
	Timeout time.Duration `yaml:"timeout"`
}

// LoadCatalog loads the interop catalog from the embedded YAML, or from the
// file path specified by the OTE_INTEROP_CATALOG environment variable.
func LoadCatalog() (*Catalog, error) {
	data := embeddedCatalog
	if override := os.Getenv("OTE_INTEROP_CATALOG"); override != "" {
		var err error
		data, err = os.ReadFile(override)
		if err != nil {
			return nil, fmt.Errorf("reading catalog override %s: %w", override, err)
		}
	}
	return ParseCatalog(data)
}

// ParseCatalog parses raw YAML bytes into a validated Catalog.
func ParseCatalog(data []byte) (*Catalog, error) {
	var cat Catalog
	if err := yaml.Unmarshal(data, &cat); err != nil {
		return nil, fmt.Errorf("parsing catalog YAML: %w", err)
	}
	if err := cat.Validate(); err != nil {
		return nil, err
	}
	return &cat, nil
}

// Validate checks that the catalog is well-formed: at least one product,
// each product has a display name and at least one step, each step has a
// name, a non-empty command, and a positive timeout.
func (c *Catalog) Validate() error {
	if len(c.Products) == 0 {
		return fmt.Errorf("catalog has no products")
	}
	for id, p := range c.Products {
		if p.DisplayName == "" {
			return fmt.Errorf("product %q has no display_name", id)
		}
		if len(p.Steps) == 0 {
			return fmt.Errorf("product %q has no steps", id)
		}
		for i, s := range p.Steps {
			if s.Name == "" {
				return fmt.Errorf("product %q step %d has no name", id, i)
			}
			if len(s.Command) == 0 {
				return fmt.Errorf("product %q step %q has no command", id, s.Name)
			}
			if s.Timeout <= 0 {
				return fmt.Errorf("product %q step %q has non-positive timeout", id, s.Name)
			}
		}
	}
	return nil
}
