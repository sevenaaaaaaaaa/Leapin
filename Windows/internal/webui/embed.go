package webui

import (
	"embed"
	"io/fs"
)

//go:embed assets/*
var rawFS embed.FS

func FS() fs.FS {
	sub, err := fs.Sub(rawFS, "assets")
	if err != nil {
		return rawFS
	}
	return sub
}
