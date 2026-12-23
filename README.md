# physique-analytics

A personal fitness app that brings workouts, meals, and body composition together so you can see how training and nutrition relate over time.

[日本語](README.ja.md) · [Run the demo locally](#how-to-run) · [CI](https://github.com/Kenyan822/physique-analytics/actions/workflows/ci.yml)

## Screenshots

The iOS app is shown with fictional workout, meal, and body composition records.

| Workout logging | Nutrition | Daily summary |
| --- | --- | --- |
| <img src="docs/images/ios-workout-log.png" width="180" alt="iOS workout log with bench press sets and a squat set prefilled from the previous workout"> | <img src="docs/images/ios-nutrition.png" width="180" alt="iOS nutrition log with remaining calories and macros and two logged meals"> | <img src="docs/images/ios-daily-summary.png" width="180" alt="iOS daily summary with nutrition totals, workout sets, weight, and body fat percentage"> |
| Log sets with weight, reps, and reps in reserve. | See how much of your daily nutrition budget remains. | Review nutrition, training, and body composition for one day. |

## Architecture

![System architecture showing Web and iOS clients, Supabase Auth, the Go API and shared analytics, data storage, and local MCP tooling](docs/images/architecture.svg)

<details>
<summary>Mermaid source</summary>

```mermaid
flowchart TD
    Browser["Browser"]
    Web["Next.js Web<br/>Vercel"]
    IOS["SwiftUI app<br/>iPhone with HealthKit"]
    Auth["Supabase Auth"]
    API["Go REST API<br/>Google Cloud Run"]
    Analytics["Shared Go analytics package"]
    Pool["Supavisor<br/>Transaction pool"]
    DB[("PostgreSQL 17<br/>Supabase")]
    R2[("Cloudflare R2<br/>Optional photo storage")]
    MCP["Go MCP server<br/>Local process"]
    Claude["Claude Code"]

    Browser -->|Pages and form submissions| Web
    Web <-->|Sessions| Auth
    IOS <-->|Sessions| Auth
    Web <-->|Server-side REST and JWT| API
    IOS <-->|REST logging and sync| API
    API -->|Keys for JWT checks| Auth
    API -->|Calls| Analytics
    API <-->|Records and plan settings| Pool
    Pool <--> DB
    Browser -.->|Signed photo reads| R2
    Claude <-->|MCP over stdio| MCP
    MCP -->|Calls| Analytics
    MCP <-->|Direct SQL| DB
```

</details>

Web and iOS queue workout entries during network interruptions and send them after reconnecting. The Go API verifies Supabase JWTs against an account allowlist and issues short-lived URLs for photos in R2. The API uses the shared analytics package for estimated one-rep max and monthly targets. [Architecture](docs/03-architecture/01-overview.md) · [Infrastructure](docs/03-architecture/03-infrastructure.md)

The local MCP server reuses the Go analytics for weekly reports and questions such as how sleep correlates with next-day training volume. The weekly report estimates energy expenditure from logged meals and weight trends, detects training stalls, and suggests actions for the next week. The correlation tool flags results based on fewer than 90 matched observations. [Analytics rules](docs/02-requirements/02-analytics-rules.md)

## Key design decisions

| Decision | Why |
| --- | --- |
| [Keep personal records out of Git (ADR 0002)](docs/06-adr/0002-separate-personal-data.md) | The public repository can be cloned and tested with synthetic fixtures while personal measurements and photos stay private. |
| [Define one REST contract (ADR 0007)](docs/06-adr/0007-openapi-schema-driven.md) | OpenAPI defines the contract. Go and TypeScript types are generated from it, and the Swift client follows the same spec. |
| [Use MCP for exploratory analysis (ADR 0010)](docs/06-adr/0010-mcp-over-analysis-ui.md) | Web has daily summaries and planning views. MCP tools answer questions that change as new data comes in. |
| [Share one Go analytics package (ADR 0011)](docs/06-adr/0011-go-analytics.md) | The API and MCP reuse the same calculations. The original Python implementation provides a reference for validating the port. |
| [Resolve sync conflicts with timestamps and soft deletes (ADR 0014)](docs/06-adr/0014-sync-conflict-resolution.md) | Retaining deletion timestamps lets sync resolve conflicts without reviving records when an offline device reconnects. |
| [Version nutrition targets by effective date (ADR 0018)](docs/06-adr/0018-versioned-nutrition-targets.md) | Historical food logs stay comparable to the targets that applied on the day they were recorded. |

[All architecture decision records](docs/06-adr/README.md)

## Tech stack

| Area | Tools |
| --- | --- |
| API and analytics | Go, OpenAPI, pgx, Model Context Protocol. Python reference implementation for the analytics. |
| Web | Next.js App Router, React, TypeScript, Tailwind CSS |
| iOS | SwiftUI, HealthKit, URLSession |
| Data and hosting | PostgreSQL 17, Supabase Auth and Supavisor, Google Cloud Run, Vercel, Cloudflare R2 for optional photos |

## How to run

You need Docker Compose, Go as specified in [api/go.mod](api/go.mod), Node.js 24, and the pnpm version in [web/package.json](web/package.json).

Start PostgreSQL and apply the migrations from the repository root. Then start the local API.

```bash
docker compose up -d db
docker compose run --rm migrate up

cd api
DATABASE_URL='postgres://physique:dev@localhost:5432/physique?sslmode=disable' \
  AUTH_DISABLED=true go run ./cmd/server
```

The API is ready when `curl http://localhost:8080/health` returns `"status":"ok"`. The API's auth flag is for local development. The Web app still requires a Supabase Auth session. Start a [local Supabase project](https://supabase.com/docs/guides/local-development), create a confirmed email/password user under **Authentication → Users** in Studio, and add the local API URL and public key to `web/.env.local`.

```dotenv
API_BASE_URL=http://localhost:8080
NEXT_PUBLIC_SUPABASE_URL=http://127.0.0.1:54321
NEXT_PUBLIC_SUPABASE_ANON_KEY=<local Supabase publishable or anon key>
```

From the repository root in another terminal, run the Web app and sign in at [localhost:3000/log](http://localhost:3000/log).

```bash
cd web
pnpm install --frozen-lockfile
pnpm dev
```

For analysis without setting up Web or Postgres, run the [Python reference implementation](reference/README.md) against the included synthetic data. To connect the Go analytics tools to Claude Code, follow the [MCP setup](docs/03-architecture/05-mcp.md).

## Testing & CI

[GitHub Actions](.github/workflows/ci.yml) lints the OpenAPI spec and checks that generated Go and TypeScript files match it. Go tests run with the race detector and a migrated PostgreSQL 17 service. Web checks include ESLint, type checking, Vitest, and a production build. CI also runs Swift package tests, iOS simulator UI tests on relevant changes, and a Python smoke test that generates a report using synthetic data.

## How this was built

I built this as a solo project and used Claude Code and Codex as pair programmers. I made the design decisions, documented their trade-offs in ADRs, and took responsibility for verifying changes against the requirements and tests. The [development guide](CONTRIBUTING.md) describes the issue, PR, and CI workflow I use to keep that work reviewable.

[Project documentation](docs/README.md) · [MIT License](LICENSE)
