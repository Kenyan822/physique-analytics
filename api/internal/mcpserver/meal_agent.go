package mcpserver

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/Kenyan822/physique-analytics/api/internal/repository"
	"github.com/Kenyan822/physique-analytics/api/internal/timeutil"
)

// --- 食事の推定エージェント用のサーバ（ADR-0019） ---
//
// 分析用のサーバ（New）とは別に組む。**記録（log_meal）と任意の SQL（query）を
// 登録しない。** エージェントは Web の成分表を読むので、そこに指示が埋め込まれていても
// 届く先を成分表のキャッシュと店の履歴に限る。--allowedTools で絞るより確実。

// AgentDeps はエージェント用のサーバが使うリポジトリ。
type AgentDeps struct {
	Drafts     *repository.MealDraft
	ChainMenus *repository.ChainMenu
}

// NewMealAgent はエージェント用の MCP サーバを作る。
func NewMealAgent(d AgentDeps) *mcp.Server {
	s := mcp.NewServer(&mcp.Implementation{Name: "physique-meal-agent", Version: "0.1.0"}, nil)

	mcp.AddTool(s, &mcp.Tool{
		Name:        "search_meals_at_place",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
		Description: "その店で過去に確定した食事を、記録した回数の多い順に返す。店名は部分一致。" +
			"同じ店で同じものを頼むことが多いので、メニューの特定の手がかりにする。",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in searchMealsAtPlaceIn) (*mcp.CallToolResult, searchMealsAtPlaceOut, error) {
		out, err := searchMealsAtPlace(ctx, d, in)

		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "get_chain_menu",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true},
		Description: "保存済みのチェーン店の栄養成分表を返す。ageDays は取得からの日数。" +
			"写真と一致する行が無い（新商品の可能性）か、古ければ公式サイトから取り直して save_chain_menu で保存する。",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in getChainMenuIn) (*mcp.CallToolResult, getChainMenuOut, error) {
		out, err := getChainMenu(ctx, d, in)

		return nil, out, err
	})

	mcp.AddTool(s, &mcp.Tool{
		Name: "save_chain_menu",
		Annotations: &mcp.ToolAnnotations{
			// 履歴に1行足すだけ。既存の表は消さない
			ReadOnlyHint: false, DestructiveHint: ptr(false),
		},
		Description: "公式サイトから読んだ栄養成分表を保存する。**公式の表から読んだ値だけを入れる。**" +
			"サイズ違い（並・大盛など）は variant に分けて1行ずつ入れる。トッピングやサイドも1行ずつ。" +
			"表の注記（「みそ汁を含む」など）は note に残す。",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in saveChainMenuIn) (*mcp.CallToolResult, saveChainMenuOut, error) {
		out, err := saveChainMenu(ctx, d, in)

		return nil, out, err
	})

	httpClient := guardedClient()
	mcp.AddTool(s, &mcp.Tool{
		Name:        "fetch_raw",
		Annotations: &mcp.ToolAnnotations{ReadOnlyHint: true, OpenWorldHint: ptr(true)},
		Description: "URL を開き、中身を要約せずにそのまま返す。WebFetch で値が読めないページ（値を JavaScript で表示している）で、" +
			"ページの中の <script src>・スクリプトの中の API や JSON の URL・JSON の中の値を探すのに使う。" +
			"find に語を渡すと、本文の代わりに各語の前後だけを返す（大きな JSON から1行だけ取れる）。PDF は読めない。",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in fetchRawIn) (*mcp.CallToolResult, fetchRawOut, error) {
		out, err := fetchRaw(ctx, httpClient, in)

		return nil, out, err
	})

	return s
}

type searchMealsAtPlaceIn struct {
	Place string `json:"place" jsonschema:"店名。チェーン名だけでもよい"`
	Limit int    `json:"limit,omitempty" jsonschema:"最大件数。省略時は 20"`
}

// placeMealOut は MCP の出力用。openapi_types.Date はスキーマを生成できないので文字列にする
type placeMealOut struct {
	Name     string   `json:"name"`
	Qty      *string  `json:"qty,omitempty"`
	Kcal     *int     `json:"kcal,omitempty"`
	ProteinG *float32 `json:"proteinG,omitempty"`
	FatG     *float32 `json:"fatG,omitempty"`
	CarbG    *float32 `json:"carbG,omitempty"`
	Count    int      `json:"count" jsonschema:"記録した回数"`
	LastDate string   `json:"lastDate" jsonschema:"最後に記録した日"`
}

type searchMealsAtPlaceOut struct {
	Meals []placeMealOut `json:"meals"`
}

func searchMealsAtPlace(ctx context.Context, d AgentDeps, in searchMealsAtPlaceIn) (searchMealsAtPlaceOut, error) {
	place := strings.TrimSpace(in.Place)
	if place == "" {
		return searchMealsAtPlaceOut{}, errors.New("店名を指定する")
	}
	limit := in.Limit
	if limit <= 0 || limit > 50 {
		limit = 20
	}

	meals, err := d.Drafts.MealsAtPlace(ctx, place, limit)
	if err != nil {
		return searchMealsAtPlaceOut{}, err
	}

	out := make([]placeMealOut, len(meals))
	for i, m := range meals {
		out[i] = placeMealOut{
			Name: m.Name, Qty: m.Qty, Kcal: m.Kcal, ProteinG: m.ProteinG, FatG: m.FatG, CarbG: m.CarbG,
			Count: m.Count, LastDate: m.LastDate.Format("2006-01-02"),
		}
	}

	return searchMealsAtPlaceOut{Meals: out}, nil
}

// chainMenuItem は成分表の1行。型を決めておくと、エージェントが入れる形が揃う。
type chainMenuItem struct {
	Name     string   `json:"name" jsonschema:"メニュー名（牛めし など）"`
	Variant  string   `json:"variant,omitempty" jsonschema:"サイズや種類（並・大盛・単品 など）"`
	Kcal     int      `json:"kcal" jsonschema:"エネルギー kcal"`
	ProteinG *float64 `json:"proteinG,omitempty" jsonschema:"たんぱく質 g"`
	FatG     *float64 `json:"fatG,omitempty" jsonschema:"脂質 g"`
	CarbG    *float64 `json:"carbG,omitempty" jsonschema:"炭水化物 g（表が糖質と食物繊維に分けていれば合計）"`
	Note     string   `json:"note,omitempty" jsonschema:"表の注記"`
}

type getChainMenuIn struct {
	Chain string `json:"chain" jsonschema:"チェーン名（店舗名を含めない）"`
}

type getChainMenuOut struct {
	Found      bool            `json:"found"`
	Chain      string          `json:"chain,omitempty"`
	SourceURLs []string        `json:"sourceUrls,omitempty"`
	Items      []chainMenuItem `json:"items,omitempty"`
	FetchedAt  string          `json:"fetchedAt,omitempty"`
	AgeDays    int             `json:"ageDays"`
}

func getChainMenu(ctx context.Context, d AgentDeps, in getChainMenuIn) (getChainMenuOut, error) {
	chain := strings.TrimSpace(in.Chain)
	if chain == "" {
		return getChainMenuOut{}, errors.New("チェーン名を指定する")
	}

	row, err := d.ChainMenus.Latest(ctx, chain)
	if err != nil || row == nil {
		return getChainMenuOut{}, err
	}

	var items []chainMenuItem
	if err := json.Unmarshal(row.Items, &items); err != nil {
		return getChainMenuOut{}, fmt.Errorf("保存した表を読めない: %w", err)
	}

	return getChainMenuOut{
		Found: true, Chain: row.Chain, SourceURLs: row.SourceURLs, Items: items,
		FetchedAt: row.FetchedAt.In(timeutil.JST).Format(time.RFC3339),
		AgeDays:   int(timeutil.Now().Sub(row.FetchedAt).Hours() / 24),
	}, nil
}

type saveChainMenuIn struct {
	Chain      string          `json:"chain" jsonschema:"チェーン名（店舗名を含めない）"`
	SourceURLs []string        `json:"sourceUrls" jsonschema:"読んだ成分表の URL"`
	Items      []chainMenuItem `json:"items" jsonschema:"表の行。サイズ違いは variant で分ける"`
}

type saveChainMenuOut struct {
	Saved int `json:"saved"`
}

func saveChainMenu(ctx context.Context, d AgentDeps, in saveChainMenuIn) (saveChainMenuOut, error) {
	chain := strings.TrimSpace(in.Chain)
	switch {
	case chain == "":
		return saveChainMenuOut{}, errors.New("チェーン名を指定する")
	case len(in.Items) == 0:
		return saveChainMenuOut{}, errors.New("表の行が無い")
	}

	items, err := json.Marshal(in.Items)
	if err != nil {
		return saveChainMenuOut{}, fmt.Errorf("表を組み立てられない: %w", err)
	}
	if _, err := d.ChainMenus.Save(ctx, chain, in.SourceURLs, items); err != nil {
		return saveChainMenuOut{}, err
	}

	return saveChainMenuOut{Saved: len(in.Items)}, nil
}
