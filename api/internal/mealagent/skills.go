package mealagent

import (
	"embed"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
)

// skillFiles はエージェントに渡すスキル（手順書）。
//
// **バイナリに埋め込み、推定のたびに作業ディレクトリの .claude/skills/ に置く。**
// Claude Code は作業ディレクトリのスキルを読む（--setting-sources project）。
// イメージに別のファイルとして置くより、コードと一緒に版が揃う。
//
//go:embed skills
var skillFiles embed.FS

// placeSkills は dir/.claude/skills/ にスキルを書き出す。
func placeSkills(dir string) error {
	return fs.WalkDir(skillFiles, "skills", func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		dst := filepath.Join(dir, ".claude", path)
		if d.IsDir() {
			return os.MkdirAll(dst, 0o700)
		}
		b, err := skillFiles.ReadFile(path)
		if err != nil {
			return fmt.Errorf("スキルを読めない: %w", err)
		}

		return os.WriteFile(dst, b, 0o600)
	})
}
