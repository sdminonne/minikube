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
	"fmt"
	"strings"

	"k8s.io/minikube/pkg/addons"
	"k8s.io/minikube/pkg/minikube/assets"
	"k8s.io/minikube/pkg/minikube/config"
	"k8s.io/minikube/pkg/minikube/exit"
	"k8s.io/minikube/pkg/minikube/mustload"
	"k8s.io/minikube/pkg/minikube/out"
	"k8s.io/minikube/pkg/minikube/reason"
	"k8s.io/minikube/pkg/minikube/run"
	"k8s.io/minikube/pkg/minikube/style"
)

type hypershiftAddonConfig struct {
	OperatorImage string `json:"operator-image"`
	CapkImage     string `json:"capk-image"`
}

func currentHypershiftImage(cfg *config.ClusterConfig, key string) string {
	if cfg != nil && cfg.CustomAddonImages != nil {
		if img := cfg.CustomAddonImages[key]; img != "" {
			if reg := cfg.CustomAddonRegistries[key]; reg != "" {
				return strings.TrimSuffix(reg, "/") + "/" + img
			}
			return img
		}
	}
	addon := assets.Addons["hypershift"]
	if addon == nil {
		return ""
	}
	img := addon.Images[key]
	reg := addon.Registries[key]
	if cfg != nil && cfg.CustomAddonRegistries != nil {
		if customReg := cfg.CustomAddonRegistries[key]; customReg != "" {
			reg = customReg
		}
	}
	if reg != "" {
		return strings.TrimSuffix(reg, "/") + "/" + img
	}
	return img
}

func applyHypershiftConfig(cfg *config.ClusterConfig, hc hypershiftAddonConfig) bool {
	operatorImage := strings.TrimSpace(hc.OperatorImage)
	capkImage := strings.TrimSpace(hc.CapkImage)

	if operatorImage == "" && capkImage == "" {
		return false
	}

	if cfg.CustomAddonImages == nil {
		cfg.CustomAddonImages = make(map[string]string)
	}

	if operatorImage != "" {
		cfg.CustomAddonImages["HypershiftOperator"] = operatorImage
		delete(cfg.CustomAddonRegistries, "HypershiftOperator")
	}
	if capkImage != "" {
		cfg.CustomAddonImages["KubevirtCapiProvider"] = capkImage
		delete(cfg.CustomAddonRegistries, "KubevirtCapiProvider")
	}
	return true
}

// processHypershiftConfig configures the hypershift addon images from a config file or interactive prompts.
func processHypershiftConfig(profile string, ac *addonConfig, options *run.CommandOptions) {
	_, cfg := mustload.Partial(profile, options)

	hc := hypershiftAddonConfig{}
	if ac != nil {
		hc = ac.Hypershift
	}

	if addonConfigFile != "" {
		if strings.TrimSpace(hc.OperatorImage) == "" && strings.TrimSpace(hc.CapkImage) == "" {
			exit.Message(reason.Usage, "config file must specify at least one of addons.hypershift.operator-image or addons.hypershift.capk-image")
		}
	} else {
		curOp := currentHypershiftImage(cfg, "HypershiftOperator")
		curCapk := currentHypershiftImage(cfg, "KubevirtCapiProvider")

		hc.OperatorImage = AskForStaticValueOptional(fmt.Sprintf("-- Enter HyperShift operator image (current: %s, leave empty to keep): ", curOp))
		hc.CapkImage = AskForStaticValueOptional(fmt.Sprintf("-- Enter KubeVirt CAPI provider image (current: %s, leave empty to keep): ", curCapk))
	}

	if !applyHypershiftConfig(cfg, hc) {
		out.Styled(style.Meh, "No changes made to hypershift addon configuration.")
		return
	}

	if err := config.SaveProfile(profile, cfg); err != nil {
		out.ErrT(style.Fatal, "Failed to save config {{.profile}}", out.V{"profile": profile})
	}

	addon := assets.Addons["hypershift"]
	if addon != nil && addon.IsEnabled(cfg) {
		// Re-enable hypershift addon to regenerate and apply manifests with the updated images
		if err := addons.EnableOrDisableAddon(cfg, "hypershift", "true", options); err != nil {
			out.ErrT(style.Fatal, "Failed to configure hypershift {{.profile}}: {{.error}}", out.V{"profile": profile, "error": err})
		}
	}
}
