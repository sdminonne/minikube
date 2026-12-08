/*
Copyright 2026 The Kubernetes Authors All rights reserved.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package config

import (
	"os"
	"path/filepath"
	"testing"

	"k8s.io/minikube/pkg/minikube/config"
)

func TestLoadHypershiftAddonConfigFile(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "hypershift.json")
	content := `{
  "addons": {
    "hypershift": {
      "operator-image": "localhost/hypershift-operator:dev",
      "capk-image": "quay.io/my-org/capk-manager:dev"
    }
  }
}`
	if err := os.WriteFile(cfgPath, []byte(content), 0600); err != nil {
		t.Fatalf("failed to write temp config: %v", err)
	}

	ac := loadAddonConfigFile("hypershift", cfgPath)
	if ac.Hypershift.OperatorImage != "localhost/hypershift-operator:dev" {
		t.Errorf("OperatorImage = %q, want %q", ac.Hypershift.OperatorImage, "localhost/hypershift-operator:dev")
	}
	if ac.Hypershift.CapkImage != "quay.io/my-org/capk-manager:dev" {
		t.Errorf("CapkImage = %q, want %q", ac.Hypershift.CapkImage, "quay.io/my-org/capk-manager:dev")
	}
}

func TestApplyHypershiftConfig(t *testing.T) {
	t.Run("empty config makes no changes", func(t *testing.T) {
		cfg := &config.ClusterConfig{}
		if changed := applyHypershiftConfig(cfg, hypershiftAddonConfig{}); changed {
			t.Fatalf("expected changed=false for empty config")
		}
		if cfg.CustomAddonImages != nil {
			t.Errorf("expected CustomAddonImages to stay nil, got %v", cfg.CustomAddonImages)
		}
	})

	t.Run("sets operator image and clears stale custom registry", func(t *testing.T) {
		cfg := &config.ClusterConfig{
			CustomAddonRegistries: map[string]string{
				"HypershiftOperator":   "old-registry.example.com",
				"KubevirtCapiProvider": "keep-registry.example.com",
			},
		}
		changed := applyHypershiftConfig(cfg, hypershiftAddonConfig{
			OperatorImage: "  localhost/hypershift-operator:dev  ",
		})
		if !changed {
			t.Fatalf("expected changed=true")
		}
		if got := cfg.CustomAddonImages["HypershiftOperator"]; got != "localhost/hypershift-operator:dev" {
			t.Errorf("CustomAddonImages[HypershiftOperator] = %q, want %q", got, "localhost/hypershift-operator:dev")
		}
		if _, ok := cfg.CustomAddonRegistries["HypershiftOperator"]; ok {
			t.Errorf("expected stale CustomAddonRegistries[HypershiftOperator] to be cleared")
		}
		if got := cfg.CustomAddonRegistries["KubevirtCapiProvider"]; got != "keep-registry.example.com" {
			t.Errorf("expected unrelated registry to remain intact, got %q", got)
		}
	})

	t.Run("sets both operator and capk images", func(t *testing.T) {
		cfg := &config.ClusterConfig{}
		changed := applyHypershiftConfig(cfg, hypershiftAddonConfig{
			OperatorImage: "localhost/hypershift-operator:dev",
			CapkImage:     "localhost/capk-manager:dev",
		})
		if !changed {
			t.Fatalf("expected changed=true")
		}
		if got := cfg.CustomAddonImages["HypershiftOperator"]; got != "localhost/hypershift-operator:dev" {
			t.Errorf("HypershiftOperator = %q, want %q", got, "localhost/hypershift-operator:dev")
		}
		if got := cfg.CustomAddonImages["KubevirtCapiProvider"]; got != "localhost/capk-manager:dev" {
			t.Errorf("KubevirtCapiProvider = %q, want %q", got, "localhost/capk-manager:dev")
		}
	})
}

func TestCurrentHypershiftImage(t *testing.T) {
	cfg := &config.ClusterConfig{}
	if got := currentHypershiftImage(cfg, "HypershiftOperator"); got != "quay.io/hypershift/hypershift-operator:latest" {
		t.Errorf("default HypershiftOperator = %q, want %q", got, "quay.io/hypershift/hypershift-operator:latest")
	}

	cfg.CustomAddonImages = map[string]string{
		"HypershiftOperator": "localhost/hypershift-operator:dev",
	}
	if got := currentHypershiftImage(cfg, "HypershiftOperator"); got != "localhost/hypershift-operator:dev" {
		t.Errorf("custom HypershiftOperator = %q, want %q", got, "localhost/hypershift-operator:dev")
	}
}
