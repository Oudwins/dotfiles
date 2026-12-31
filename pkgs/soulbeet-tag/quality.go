package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"reflect"
	"slices"
)

type qualityItem struct {
	ID      int    `json:"id,omitempty"`
	Name    string `json:"name,omitempty"`
	Quality *struct {
		ID   int    `json:"id"`
		Name string `json:"name"`
	} `json:"quality,omitempty"`
	Items   []qualityItem `json:"items"`
	Allowed bool          `json:"allowed"`
}

type qualityProfile struct {
	ID                int              `json:"id,omitempty"`
	Name              string           `json:"name"`
	UpgradeAllowed    bool             `json:"upgradeAllowed"`
	Cutoff            int              `json:"cutoff"`
	Items             []qualityItem    `json:"items"`
	FormatItems       []map[string]any `json:"formatItems"`
	MinFormatScore    int              `json:"minFormatScore"`
	CutoffFormatScore int              `json:"cutoffFormatScore"`
}

func (l *api) qualityProfile() (int, error) {
	var policy struct{ Preferred, Fallback []string }
	if err := json.Unmarshal([]byte(os.Getenv("LIDARR_QUALITY")), &policy); err != nil {
		return 0, err
	}
	var profile qualityProfile
	if err := l.call("/qualityprofile/schema", nil, &profile); err != nil {
		return 0, err
	}

	// Lidarr requires every quality exactly once. It ranks groups from worst
	// to best and treats the formats within each group as equivalent.
	preferred := qualityItem{ID: 1001, Name: "High quality lossy", Allowed: true}
	fallback := qualityItem{ID: 1000, Name: "Lossless fallback", Allowed: true}
	var disabled []qualityItem
	for _, group := range profile.Items {
		items := group.Items
		if group.Quality != nil {
			items = []qualityItem{group}
		}
		for _, item := range items {
			switch {
			case slices.Contains(policy.Preferred, item.Quality.Name):
				item.Allowed = true
				preferred.Items = append(preferred.Items, item)
			case slices.Contains(policy.Fallback, item.Quality.Name):
				item.Allowed = true
				fallback.Items = append(fallback.Items, item)
			default:
				item.Allowed = false
				disabled = append(disabled, item)
			}
		}
	}
	if len(preferred.Items) != len(policy.Preferred) || len(fallback.Items) != len(policy.Fallback) {
		return 0, errors.New("Lidarr does not recognize all configured audio qualities")
	}
	profile.Name = "High quality lossy"
	profile.UpgradeAllowed = false
	profile.Cutoff = preferred.ID
	profile.Items = append(disabled, fallback, preferred)
	var existing []qualityProfile
	if err := l.call("/qualityprofile", nil, &existing); err != nil {
		return 0, err
	}
	for _, p := range existing {
		if p.Name == profile.Name {
			profile.ID = p.ID
			if reflect.DeepEqual(p, profile) {
				return p.ID, nil
			}
			return p.ID, l.request(http.MethodPut, fmt.Sprint("/qualityprofile/", p.ID), profile, nil)
		}
	}
	var created struct{ ID int }
	if err := l.call("/qualityprofile", profile, &created); err != nil {
		return 0, err
	}
	if created.ID == 0 {
		return 0, errors.New("Lidarr did not return the new profile ID")
	}
	return created.ID, nil
}
