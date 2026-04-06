#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# cleanup-stale.sh — Classify and clean up stale branches and PRs
#
# Strategy: classify branches into 4 buckets with different risk levels,
# then apply the appropriate action for each bucket.
#
#   Bucket 1: Merged PR branches     → safe to delete (unless long-lived)
#   Bucket 2: Closed-unmerged PRs    → delete if abandoned (age threshold)
#   Bucket 3: Open stale PRs         → close the PR (never delete branch)
#   Bucket 4: Orphan branches (no PR)→ delete if old + unprotected
# =============================================================================

# Defaults
STALE_DAYS=90
ORPHAN_DAYS=180
PROTECTED_REGEX='^(main|master|develop|release/.*|hotfix/.*|production|staging)$'
LONG_LIVED_REGEX='^(main|master|develop|release/.*|hotfix/.*|production|staging|env/.*)$'
DELETE_MODE=false
SKIP_DRAFT=false
JSON_OUTPUT=false
REPO=""

# Temp files for the 4 buckets
BUCKET_MERGED=""
BUCKET_CLOSED=""
BUCKET_STALE_OPEN=""
BUCKET_ORPHAN=""
PROTECTION_WARNINGS=""

# Counters
DELETED_BRANCHES=0
CLOSED_PRS=0
ERRORS=0
BLOCKED_PROTECTED=0

# ---------------------------------------------------------------------------
# Colors (respects NO_COLOR)
# ---------------------------------------------------------------------------
if [[ -z "${NO_COLOR:-}" && -t 1 ]]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[0;33m'
  BLUE='\033[0;34m'
  CYAN='\033[0;36m'
  BOLD='\033[1m'
  DIM='\033[2m'
  RESET='\033[0m'
else
  RED='' GREEN='' YELLOW='' BLUE='' CYAN='' BOLD='' DIM='' RESET=''
fi

# Log functions write to stderr only in JSON mode (to keep stdout clean for JSON).
# In normal mode they write to stdout so report + actions stay in order.
_log_fd() { if $JSON_OUTPUT; then echo -e "$*" >&2; else echo -e "$*"; fi; }
log_info()  { _log_fd "${BLUE}ℹ${RESET} $*"; }
log_warn()  { _log_fd "${YELLOW}⚠${RESET} $*"; }
log_error() { _log_fd "${RED}✖${RESET} $*"; }
log_ok()    { _log_fd "${GREEN}✔${RESET} $*"; }

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
  cat <<'USAGE'
Usage: cleanup-stale.sh [OPTIONS]

Classify and clean up stale branches and PRs in a GitHub repository.
Branches are sorted into 4 risk-based buckets with different actions:

  Bucket 1 — Merged PR branches:     delete (unless long-lived pattern)
  Bucket 2 — Closed-unmerged PR branches: delete if old enough
  Bucket 3 — Open stale PRs:         close PR only (never delete branch)
  Bucket 4 — Orphan branches (no PR): delete if old + unprotected

Options:
  --stale-days N             Days of inactivity for open PRs (default: 90)
  --orphan-days N            Days since last commit for orphan branches (default: 180)
  --protected REGEX          Regex for protected branch names
                             (default: ^(main|master|develop|release/.*|hotfix/.*|production|staging)$)
  --long-lived REGEX         Regex for long-lived branches that should never be deleted
                             (default: ^(main|master|develop|release/.*|hotfix/.*|production|staging|env/.*)$)
  --repository OWNER/REPO   GitHub repository to work with (default: auto-detect)
  --delete                   Execute cleanup actions (default: dry-run report only)
  --skip-draft               Exclude draft PRs from stale detection
  --json                     Output results as JSON
  -h, --help                 Show this help message

Examples:
  # Dry-run report with defaults
  cleanup-stale.sh

  # Target a specific repository
  cleanup-stale.sh --repository xygeni/scanner

  # More aggressive orphan threshold
  cleanup-stale.sh --orphan-days 90

  # Execute cleanup (merged branches + close stale PRs + orphan branches)
  cleanup-stale.sh --delete
USAGE
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --stale-days)
        [[ -z "${2:-}" || ! "$2" =~ ^[0-9]+$ ]] && { log_error "--stale-days requires a positive integer"; exit 1; }
        STALE_DAYS="$2"; shift 2 ;;
      --orphan-days)
        [[ -z "${2:-}" || ! "$2" =~ ^[0-9]+$ ]] && { log_error "--orphan-days requires a positive integer"; exit 1; }
        ORPHAN_DAYS="$2"; shift 2 ;;
      --protected)
        [[ -z "${2:-}" ]] && { log_error "--protected requires a regex pattern"; exit 1; }
        PROTECTED_REGEX="$2"; shift 2 ;;
      --long-lived)
        [[ -z "${2:-}" ]] && { log_error "--long-lived requires a regex pattern"; exit 1; }
        LONG_LIVED_REGEX="$2"; shift 2 ;;
      --repository)
        [[ -z "${2:-}" ]] && { log_error "--repository requires OWNER/REPO format"; exit 1; }
        REPO="$2"; shift 2 ;;
      --delete)
        DELETE_MODE=true; shift ;;
      --skip-draft)
        SKIP_DRAFT=true; shift ;;
      --json)
        JSON_OUTPUT=true; shift ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------
check_prerequisites() {
  if ! command -v gh &>/dev/null; then
    log_error "'gh' CLI is not installed. See https://cli.github.com/"
    exit 1
  fi

  if ! gh auth status &>/dev/null; then
    log_error "'gh' is not authenticated. Run 'gh auth login' first."
    exit 1
  fi

  if ! command -v jq &>/dev/null; then
    log_error "'jq' is not installed."
    exit 1
  fi

  # Determine repository (skip if already set via --repository)
  if [[ -z "$REPO" ]]; then
    if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
      REPO="$GITHUB_REPOSITORY"
    elif git rev-parse --is-inside-work-tree &>/dev/null; then
      REPO=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null) || true
    fi
  fi

  if [[ -z "$REPO" ]]; then
    log_error "Could not determine repository. Use --repository OWNER/REPO, run inside a git repo, or set GITHUB_REPOSITORY."
    exit 1
  fi

  log_info "Repository: ${BOLD}${REPO}${RESET}"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
days_since() {
  local target_epoch now_epoch
  target_epoch=$(date -d "$1" +%s 2>/dev/null || date -jf "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null)
  now_epoch=$(date +%s)
  echo $(( (now_epoch - target_epoch) / 86400 ))
}

is_long_lived() {
  echo "$1" | grep -qE "$LONG_LIVED_REGEX"
}

is_protected() {
  echo "$1" | grep -qE "$PROTECTED_REGEX"
}

cleanup_temp() {
  for f in "$BUCKET_MERGED" "$BUCKET_CLOSED" "$BUCKET_STALE_OPEN" "$BUCKET_ORPHAN" "$PROTECTION_WARNINGS"; do
    [[ -n "$f" && -f "$f" ]] && rm -f "$f" || true
  done
}
trap cleanup_temp EXIT

init_temp_files() {
  BUCKET_MERGED=$(mktemp)
  BUCKET_CLOSED=$(mktemp)
  BUCKET_STALE_OPEN=$(mktemp)
  BUCKET_ORPHAN=$(mktemp)
  PROTECTION_WARNINGS=$(mktemp)
  for f in "$BUCKET_MERGED" "$BUCKET_CLOSED" "$BUCKET_STALE_OPEN" "$BUCKET_ORPHAN" "$PROTECTION_WARNINGS"; do
    echo "[]" > "$f"
  done
}

append_json() {
  local file="$1" entry="$2"
  local current
  current=$(cat "$file")
  echo "$current" | jq -c --argjson entry "$entry" '. + [$entry]' > "$file"
}

# ---------------------------------------------------------------------------
# Fetch all data upfront (minimize API calls)
# ---------------------------------------------------------------------------
fetch_repo_data() {
  log_info "Fetching repository data..."

  # Default branch
  DEFAULT_BRANCH=$(gh repo view "$REPO" --json defaultBranchRef -q '.defaultBranchRef.name')
  log_info "Default branch: ${DEFAULT_BRANCH}"

  # All PRs (open, closed, merged) — we need all states for classification
  log_info "Fetching pull requests..."
  ALL_PRS_JSON=$(gh pr list --repo "$REPO" --state all --limit 500 \
    --json number,title,author,updatedAt,isDraft,headRefName,state,mergedAt,closedAt)

  # All remote branches
  log_info "Fetching branches..."
  ALL_BRANCHES_JSON=$(gh api --paginate "/repos/${REPO}/branches" \
    --jq '.[] | {name: .name, sha: .commit.sha, protected: .protected}' 2>/dev/null)

  # Branch protection rules (for advisory analysis)
  log_info "Checking branch protection rules..."
  PROTECTION_RULES_JSON=$(gh api "/repos/${REPO}/branches" --paginate \
    --jq '[.[] | select(.protected == true) | .name]' 2>/dev/null) || PROTECTION_RULES_JSON="[]"

  # Repo-level rulesets (may fail on older plans)
  REPO_RULESETS_JSON=$(gh api "/repos/${REPO}/rulesets" 2>/dev/null) || REPO_RULESETS_JSON="[]"

  # Org-level rulesets
  local org
  org="${REPO%%/*}"
  ORG_RULESETS_JSON=$(gh api "/orgs/${org}/rulesets" 2>/dev/null) || ORG_RULESETS_JSON="[]"

  # Repo settings (auto-delete head branches)
  REPO_SETTINGS_JSON=$(gh api "/repos/${REPO}" --jq '{delete_branch_on_merge: .delete_branch_on_merge}' 2>/dev/null) || REPO_SETTINGS_JSON='{}'

  # Combined rulesets for analysis
  RULESETS_JSON=$(echo "$REPO_RULESETS_JSON" "$ORG_RULESETS_JSON" | jq -s 'add // []')
}

# ---------------------------------------------------------------------------
# Classify branches into 4 buckets
# ---------------------------------------------------------------------------
classify_branches() {
  log_info "Classifying branches into buckets..."

  # Build lookup maps from PRs
  # Map: branch_name -> list of PRs with their states
  local branch_pr_map
  branch_pr_map=$(echo "$ALL_PRS_JSON" | jq -c '
    group_by(.headRefName) | map({
      key: .[0].headRefName,
      value: [.[] | {number, state, title, author: .author.login, updatedAt, mergedAt, closedAt, isDraft}]
    }) | from_entries
  ')

  # Process each branch
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue

    local branch_name branch_sha branch_protected
    branch_name=$(echo "$line" | jq -r '.name')
    branch_sha=$(echo "$line" | jq -r '.sha')
    branch_protected=$(echo "$line" | jq -r '.protected')

    # Always skip default branch
    if [[ "$branch_name" == "$DEFAULT_BRANCH" ]]; then
      continue
    fi

    # Get PRs associated with this branch
    local prs_for_branch
    prs_for_branch=$(echo "$branch_pr_map" | jq -c --arg b "$branch_name" '.[$b] // []')
    local pr_count
    pr_count=$(echo "$prs_for_branch" | jq 'length')

    # Determine the most relevant PR state
    local has_open has_merged has_closed_unmerged
    has_open=$(echo "$prs_for_branch" | jq '[.[] | select(.state == "OPEN")] | length')
    has_merged=$(echo "$prs_for_branch" | jq '[.[] | select(.state == "MERGED")] | length')
    has_closed_unmerged=$(echo "$prs_for_branch" | jq '[.[] | select(.state == "CLOSED")] | length')

    # --- Bucket 3: Open stale PRs (never delete branch, may close PR) ---
    if [[ "$has_open" -gt 0 ]]; then
      local open_prs
      open_prs=$(echo "$prs_for_branch" | jq -c "[.[] | select(.state == \"OPEN\")]")

      echo "$open_prs" | jq -c '.[]' | while IFS= read -r pr; do
        local updated_at days pr_number is_draft
        updated_at=$(echo "$pr" | jq -r '.updatedAt')
        days=$(days_since "$updated_at")
        pr_number=$(echo "$pr" | jq -r '.number')
        is_draft=$(echo "$pr" | jq -r '.isDraft')

        # Skip drafts if requested
        if $SKIP_DRAFT && [[ "$is_draft" == "true" ]]; then
          continue
        fi

        if [[ $days -gt $STALE_DAYS ]]; then
          local entry
          entry=$(echo "$pr" | jq -c --argjson days "$days" --arg branch "$branch_name" \
            '{number, title, author, updatedAt: (.updatedAt | split("T")[0]), days_stale: $days, isDraft, branch: $branch}')
          append_json "$BUCKET_STALE_OPEN" "$entry"
        fi
      done
      continue
    fi

    # --- Bucket 1: Merged PR branches ---
    if [[ "$has_merged" -gt 0 ]]; then
      # Skip long-lived branches (release/*, hotfix/*, env/*, etc.)
      if is_long_lived "$branch_name"; then
        continue
      fi

      local latest_merged
      latest_merged=$(echo "$prs_for_branch" | jq -c '[.[] | select(.state == "MERGED")] | sort_by(.mergedAt) | last')
      local merged_at pr_number pr_title pr_author
      merged_at=$(echo "$latest_merged" | jq -r '.mergedAt | split("T")[0]')
      pr_number=$(echo "$latest_merged" | jq -r '.number')
      pr_title=$(echo "$latest_merged" | jq -r '.title')
      pr_author=$(echo "$latest_merged" | jq -r '.author')

      local entry
      entry=$(jq -n -c \
        --arg name "$branch_name" \
        --arg merged_at "$merged_at" \
        --argjson pr_number "$pr_number" \
        --arg pr_title "$pr_title" \
        --arg pr_author "$pr_author" \
        --argjson is_protected "$([ "$branch_protected" = "true" ] && echo true || echo false)" \
        '{name: $name, merged_at: $merged_at, pr_number: $pr_number, pr_title: $pr_title, pr_author: $pr_author, is_protected: $is_protected}')
      append_json "$BUCKET_MERGED" "$entry"

      # Flag if protected (will need attention)
      if [[ "$branch_protected" == "true" ]]; then
        local warn
        warn=$(jq -n -c --arg name "$branch_name" --arg reason "Merged PR branch is protected — cannot auto-delete" \
          '{branch: $name, reason: $reason}')
        append_json "$PROTECTION_WARNINGS" "$warn"
        ((BLOCKED_PROTECTED++)) || true
      fi
      continue
    fi

    # --- Bucket 2: Closed-unmerged PR branches ---
    if [[ "$has_closed_unmerged" -gt 0 ]]; then
      local latest_closed
      latest_closed=$(echo "$prs_for_branch" | jq -c '[.[] | select(.state == "CLOSED")] | sort_by(.closedAt) | last')
      local closed_at pr_number pr_title pr_author days
      closed_at=$(echo "$latest_closed" | jq -r '.closedAt')
      days=$(days_since "$closed_at")
      pr_number=$(echo "$latest_closed" | jq -r '.number')
      pr_title=$(echo "$latest_closed" | jq -r '.title')
      pr_author=$(echo "$latest_closed" | jq -r '.author')

      local entry
      entry=$(jq -n -c \
        --arg name "$branch_name" \
        --arg closed_at "${closed_at%%T*}" \
        --argjson days_since_closed "$days" \
        --argjson pr_number "$pr_number" \
        --arg pr_title "$pr_title" \
        --arg pr_author "$pr_author" \
        --argjson is_protected "$([ "$branch_protected" = "true" ] && echo true || echo false)" \
        '{name: $name, closed_at: $closed_at, days_since_closed: $days_since_closed, pr_number: $pr_number, pr_title: $pr_title, pr_author: $pr_author, is_protected: $is_protected}')
      append_json "$BUCKET_CLOSED" "$entry"

      if [[ "$branch_protected" == "true" ]]; then
        local warn
        warn=$(jq -n -c --arg name "$branch_name" --arg reason "Closed-unmerged PR branch is protected" \
          '{branch: $name, reason: $reason}')
        append_json "$PROTECTION_WARNINGS" "$warn"
        ((BLOCKED_PROTECTED++)) || true
      fi
      continue
    fi

    # --- Bucket 4: Orphan branches (no PR at all) ---
    # Skip protected/long-lived
    if is_protected "$branch_name" || is_long_lived "$branch_name"; then
      continue
    fi

    # Check last commit date
    local commit_date days
    commit_date=$(gh api "/repos/${REPO}/commits/${branch_sha}" --jq '.commit.committer.date' 2>/dev/null) || continue
    days=$(days_since "$commit_date")

    if [[ $days -gt $ORPHAN_DAYS ]]; then
      local entry
      entry=$(jq -n -c \
        --arg name "$branch_name" \
        --arg last_commit "${commit_date%%T*}" \
        --argjson days_inactive "$days" \
        --argjson is_protected "$([ "$branch_protected" = "true" ] && echo true || echo false)" \
        '{name: $name, last_commit: $last_commit, days_inactive: $days_inactive, is_protected: $is_protected}')
      append_json "$BUCKET_ORPHAN" "$entry"

      if [[ "$branch_protected" == "true" ]]; then
        local warn
        warn=$(jq -n -c --arg name "$branch_name" --arg reason "Orphan branch is protected — review protection rules" \
          '{branch: $name, reason: $reason}')
        append_json "$PROTECTION_WARNINGS" "$warn"
        ((BLOCKED_PROTECTED++)) || true
      fi
    fi

  done <<< "$ALL_BRANCHES_JSON"

  # Sort buckets
  for f in "$BUCKET_MERGED" "$BUCKET_CLOSED" "$BUCKET_ORPHAN"; do
    local sorted
    sorted=$(jq -c 'sort_by(.name)' "$f")
    echo "$sorted" > "$f"
  done
  local sorted
  sorted=$(jq -c 'sort_by(-.days_stale)' "$BUCKET_STALE_OPEN")
  echo "$sorted" > "$BUCKET_STALE_OPEN"
}

# ---------------------------------------------------------------------------
# Analyze branch protection rules and produce recommendations
# ---------------------------------------------------------------------------
analyze_protections() {
  # --- 1. Detect overly broad ruleset patterns (repo + org level) ---
  if [[ "$RULESETS_JSON" != "[]" ]]; then
    # Short-lived branch patterns that should NOT be protected
    local short_lived_pattern='refs/heads/(feature|bugfix|chore|fix|deps|dependabot|bumper|renovate|snyk-)'

    echo "$RULESETS_JSON" | jq -c '.[]' 2>/dev/null | while IFS= read -r ruleset; do
      [[ -z "$ruleset" ]] && continue
      local rs_name rs_source rs_enforcement
      rs_name=$(echo "$ruleset" | jq -r '.name // "unnamed"')
      rs_source=$(echo "$ruleset" | jq -r '.source_type // "unknown"')
      rs_enforcement=$(echo "$ruleset" | jq -r '.enforcement // "unknown"')

      # Extract include patterns
      local patterns
      patterns=$(echo "$ruleset" | jq -r '
        .conditions // {} | .ref_name // {} | .include // [] | .[]
      ' 2>/dev/null) || true

      if [[ -n "$patterns" ]]; then
        while IFS= read -r pattern; do
          [[ -z "$pattern" ]] && continue

          # Flag wildcard-all pattern
          if [[ "$pattern" == "~ALL" || "$pattern" == "refs/heads/*" || "$pattern" == "~DEFAULT_BRANCH" ]]; then
            # ~ALL or refs/heads/* protects everything — check if exclude list is adequate
            local excludes
            excludes=$(echo "$ruleset" | jq -r '.conditions.ref_name.exclude // [] | .[]' 2>/dev/null) || true
            local has_short_lived_exclude=false
            if [[ -n "$excludes" ]]; then
              if echo "$excludes" | grep -qE "$short_lived_pattern"; then
                has_short_lived_exclude=true
              fi
            fi

            if ! $has_short_lived_exclude && [[ "$pattern" != "~DEFAULT_BRANCH" ]]; then
              local warn
              warn=$(jq -n -c \
                --arg pattern "$pattern" \
                --arg ruleset "$rs_name" \
                --arg source "$rs_source" \
                --arg enforcement "$rs_enforcement" \
                --arg reason "Broad pattern protects ALL branches including short-lived ones. Add excludes for feature/*, bugfix/*, chore/*, deps/*, dependabot/*, bumper/*" \
                '{branch: $pattern, ruleset: $ruleset, source: $source, enforcement: $enforcement, reason: $reason, severity: "high"}')
              append_json "$PROTECTION_WARNINGS" "$warn"
            fi
          fi

          # Flag patterns that explicitly protect short-lived prefixes
          if echo "$pattern" | grep -qE "$short_lived_pattern"; then
            local warn
            warn=$(jq -n -c \
              --arg pattern "$pattern" \
              --arg ruleset "$rs_name" \
              --arg source "$rs_source" \
              --arg reason "Ruleset explicitly protects short-lived branch pattern — prevents cleanup" \
              '{branch: $pattern, ruleset: $ruleset, source: $source, reason: $reason, severity: "high"}')
            append_json "$PROTECTION_WARNINGS" "$warn"
          fi
        done <<< "$patterns"
      fi

      # --- 2. Check for signed commits rule (positive — we want this) ---
      local has_signed_commits
      has_signed_commits=$(echo "$ruleset" | jq '
        .rules // [] | map(select(.type == "required_signatures")) | length > 0
      ' 2>/dev/null) || has_signed_commits="false"

      # We track this for the recommendations section (absence = gap)
      if [[ "$has_signed_commits" != "true" ]]; then
        # Only warn if the ruleset targets long-lived branches
        local targets_long_lived=false
        if echo "$patterns" | grep -qE '(~DEFAULT_BRANCH|~ALL|refs/heads/main|refs/heads/master|refs/heads/develop|refs/heads/release)'; then
          targets_long_lived=true
        fi
        if $targets_long_lived; then
          local warn
          warn=$(jq -n -c \
            --arg ruleset "$rs_name" \
            --arg source "$rs_source" \
            --arg reason "Ruleset targets long-lived branches but does NOT require signed commits" \
            '{branch: "(all targets of ruleset)", ruleset: $ruleset, source: $source, reason: $reason, severity: "medium"}')
          append_json "$PROTECTION_WARNINGS" "$warn"
        fi
      fi
    done || true
  fi

  # --- 3. Detect protected short-lived branches (from API .protected flag) ---
  local protected_branches
  protected_branches=$(echo "$ALL_BRANCHES_JSON" | jq -r 'select(.protected == true) | .name' 2>/dev/null) || true
  if [[ -n "$protected_branches" ]]; then
    while IFS= read -r pb; do
      [[ -z "$pb" ]] && continue
      if echo "$pb" | grep -qE '^(feature/|bugfix/|chore/|fix/|deps/|dependabot/|bumper/|renovate/|snyk-)'; then
        local warn
        warn=$(jq -n -c --arg name "$pb" \
          --arg reason "Short-lived branch is protected — caused by overly broad protection rule or ruleset" \
          '{branch: $name, reason: $reason, severity: "high"}')
        append_json "$PROTECTION_WARNINGS" "$warn"
      fi
    done <<< "$protected_branches"
  fi

  # --- 4. Check auto-delete head branches setting ---
  local auto_delete
  auto_delete=$(echo "$REPO_SETTINGS_JSON" | jq -r '.delete_branch_on_merge // false')
  if [[ "$auto_delete" != "true" ]]; then
    local warn
    warn=$(jq -n -c \
      --arg reason "'Automatically delete head branches' is DISABLED — merged PR branches accumulate. Enable in Settings → General" \
      '{branch: "(repo setting)", reason: $reason, severity: "medium"}')
    append_json "$PROTECTION_WARNINGS" "$warn"
  fi
}

# ---------------------------------------------------------------------------
# Print report
# ---------------------------------------------------------------------------
print_report() {
  local merged_count closed_count stale_count orphan_count warn_count
  merged_count=$(jq 'length' "$BUCKET_MERGED")
  closed_count=$(jq 'length' "$BUCKET_CLOSED")
  stale_count=$(jq 'length' "$BUCKET_STALE_OPEN")
  orphan_count=$(jq 'length' "$BUCKET_ORPHAN")
  warn_count=$(jq 'length' "$PROTECTION_WARNINGS")

  local total=$((merged_count + closed_count + stale_count + orphan_count))

  # --- JSON output ---
  if $JSON_OUTPUT; then
    jq -n \
      --arg repo "$REPO" \
      --arg date "$(date +%Y-%m-%d)" \
      --argjson stale_days "$STALE_DAYS" \
      --argjson orphan_days "$ORPHAN_DAYS" \
      --argjson delete "$DELETE_MODE" \
      --slurpfile merged "$BUCKET_MERGED" \
      --slurpfile closed "$BUCKET_CLOSED" \
      --slurpfile stale_open "$BUCKET_STALE_OPEN" \
      --slurpfile orphan "$BUCKET_ORPHAN" \
      --slurpfile warnings "$PROTECTION_WARNINGS" \
      '{
        repository: $repo,
        date: $date,
        config: { stale_days: $stale_days, orphan_days: $orphan_days, delete_mode: $delete },
        buckets: {
          merged_pr_branches: $merged[0],
          closed_unmerged_pr_branches: $closed[0],
          open_stale_prs: $stale_open[0],
          orphan_branches: $orphan[0]
        },
        protection_warnings: $warnings[0],
        summary: {
          merged_pr_branches: ($merged[0] | length),
          closed_unmerged_pr_branches: ($closed[0] | length),
          open_stale_prs: ($stale_open[0] | length),
          orphan_branches: ($orphan[0] | length),
          total: (($merged[0] | length) + ($closed[0] | length) + ($stale_open[0] | length) + ($orphan[0] | length)),
          protection_warnings: ($warnings[0] | length)
        }
      }'
    return
  fi

  # --- Human-readable output ---
  local mode_label
  if $DELETE_MODE; then
    mode_label="${RED}DELETE${RESET}"
  else
    mode_label="${GREEN}DRY-RUN${RESET} (no changes will be made)"
  fi

  echo ""
  echo -e "${BOLD}================================================================${RESET}"
  echo -e "${BOLD}  BRANCH & PR CLEANUP REPORT${RESET}"
  echo -e "  Repository:       ${BOLD}${REPO}${RESET}"
  echo -e "  Date:             $(date +%Y-%m-%d)"
  echo -e "  Stale PR threshold: ${STALE_DAYS} days"
  echo -e "  Orphan threshold:   ${ORPHAN_DAYS} days"
  echo -e "  Mode:             ${mode_label}"
  echo -e "${BOLD}================================================================${RESET}"

  # Bucket 1: Merged PR branches
  echo ""
  echo -e "${BOLD}${GREEN}BUCKET 1 — MERGED PR BRANCHES (${merged_count})${RESET}"
  echo -e "${DIM}  Action: delete branch (safe — PR already merged)${RESET}"
  if [[ "$merged_count" -eq 0 ]]; then
    echo "  None found."
  else
    echo ""
    printf "  ${BOLD}%-40s %-8s %-12s %s${RESET}\n" "Branch" "PR #" "Merged" "Protected"
    printf "  %-40s %-8s %-12s %s\n" "----------------------------------------" "--------" "------------" "---------"
    jq -r '.[] | "  \(.name + "                                        " | .[0:40]) \(.pr_number | tostring | . + "        " | .[0:8]) \(.merged_at + "            " | .[0:12]) \(if .is_protected then "⚠ YES" else "no" end)"' "$BUCKET_MERGED"
  fi

  # Bucket 2: Closed-unmerged PR branches
  echo ""
  echo -e "${BOLD}${YELLOW}BUCKET 2 — CLOSED-UNMERGED PR BRANCHES (${closed_count})${RESET}"
  echo -e "${DIM}  Action: delete branch (work abandoned or superseded)${RESET}"
  if [[ "$closed_count" -eq 0 ]]; then
    echo "  None found."
  else
    echo ""
    printf "  ${BOLD}%-40s %-8s %-12s %-6s %s${RESET}\n" "Branch" "PR #" "Closed" "Days" "Protected"
    printf "  %-40s %-8s %-12s %-6s %s\n" "----------------------------------------" "--------" "------------" "------" "---------"
    jq -r '.[] | "  \(.name + "                                        " | .[0:40]) \(.pr_number | tostring | . + "        " | .[0:8]) \(.closed_at + "            " | .[0:12]) \(.days_since_closed | tostring | . + "      " | .[0:6]) \(if .is_protected then "⚠ YES" else "no" end)"' "$BUCKET_CLOSED"
  fi

  # Bucket 3: Open stale PRs
  echo ""
  echo -e "${BOLD}${CYAN}BUCKET 3 — OPEN STALE PRs (${stale_count})${RESET}"
  echo -e "${DIM}  Action: close PR with comment (branch is NOT deleted)${RESET}"
  if [[ "$stale_count" -eq 0 ]]; then
    echo "  None found."
  else
    echo ""
    printf "  ${BOLD}%-7s %-42s %-16s %-12s %s${RESET}\n" "#" "Title" "Author" "Last Active" "Days"
    printf "  %-7s %-42s %-16s %-12s %s\n" "-------" "------------------------------------------" "----------------" "------------" "----"
    jq -r '.[] | "  \(.number | tostring | . + "       " | .[0:7]) \((.title | if length > 40 then .[:37] + "..." else . end) + "                                          " | .[0:42]) \(.author + "                " | .[0:16]) \(.updatedAt + "            " | .[0:12]) \(.days_stale)"' "$BUCKET_STALE_OPEN"
  fi

  # Bucket 4: Orphan branches
  echo ""
  echo -e "${BOLD}${RED}BUCKET 4 — ORPHAN BRANCHES (${orphan_count})${RESET}"
  echo -e "${DIM}  Action: delete branch (no PR ever opened, no recent commits)${RESET}"
  if [[ "$orphan_count" -eq 0 ]]; then
    echo "  None found."
  else
    echo ""
    printf "  ${BOLD}%-40s %-14s %-6s %s${RESET}\n" "Branch" "Last Commit" "Days" "Protected"
    printf "  %-40s %-14s %-6s %s\n" "----------------------------------------" "--------------" "------" "---------"
    jq -r '.[] | "  \(.name + "                                        " | .[0:40]) \(.last_commit + "              " | .[0:14]) \(.days_inactive | tostring | . + "      " | .[0:6]) \(if .is_protected then "⚠ YES" else "no" end)"' "$BUCKET_ORPHAN"
  fi

  # Protection audit
  echo ""
  echo -e "${BOLD}${YELLOW}================================================================${RESET}"
  echo -e "${BOLD}${YELLOW}  PROTECTION RULE AUDIT${RESET}"
  echo -e "${BOLD}${YELLOW}================================================================${RESET}"

  if [[ "$warn_count" -eq 0 ]]; then
    echo ""
    log_ok "No protection issues detected."
  else
    # Group by severity
    local high_count medium_count
    high_count=$(jq '[.[] | select(.severity == "high")] | length' "$PROTECTION_WARNINGS")
    medium_count=$(jq '[.[] | select(.severity == "medium")] | length' "$PROTECTION_WARNINGS")
    local no_severity_count
    no_severity_count=$(jq '[.[] | select(.severity == null or .severity == "")] | length' "$PROTECTION_WARNINGS")

    if [[ "$high_count" -gt 0 ]]; then
      echo ""
      echo -e "  ${RED}${BOLD}HIGH SEVERITY (${high_count})${RESET} — blocking branch cleanup"
      echo ""
      jq -r '.[] | select(.severity == "high") |
        "  \(.branch)\n    Issue:   \(.reason)\n    Source:  \(.source // "repo-level") / Ruleset: \(.ruleset // "branch protection rule")\n"
      ' "$PROTECTION_WARNINGS"
    fi

    if [[ "$medium_count" -gt 0 ]]; then
      echo -e "  ${YELLOW}${BOLD}MEDIUM SEVERITY (${medium_count})${RESET} — best practice gaps"
      echo ""
      jq -r '.[] | select(.severity == "medium") |
        "  \(.branch)\n    Issue:   \(.reason)\n    Source:  \(.source // "repo-level") / Ruleset: \(.ruleset // "repo settings")\n"
      ' "$PROTECTION_WARNINGS"
    fi

    if [[ "$no_severity_count" -gt 0 ]]; then
      echo -e "  ${DIM}INFO (${no_severity_count})${RESET}"
      echo ""
      jq -r '.[] | select(.severity == null or .severity == "") |
        "  \(.branch): \(.reason)\n"
      ' "$PROTECTION_WARNINGS"
    fi
  fi

  # Always print recommendations
  echo -e "${BOLD}  RECOMMENDED RULESET ARCHITECTURE${RESET}"
  echo ""
  echo "  The recommended approach uses 2 rulesets (org or repo level):"
  echo ""
  echo -e "  ${BOLD}Ruleset 1: \"Baseline — all branches\" (signed commits)${RESET}"
  echo "    Target:      ~ALL (all branches)"
  echo "    Enforcement:  active"
  echo "    Rules:"
  echo "      • Require signed commits .............. YES"
  echo "    Purpose: minimum security baseline — ensures every commit"
  echo "    is signed regardless of branch lifecycle. Does NOT prevent"
  echo "    branch deletion, so cleanup automation works freely."
  echo ""
  echo -e "  ${BOLD}Ruleset 2: \"Long-lived branches\" (full protection)${RESET}"
  echo "    Target:      ~DEFAULT_BRANCH + refs/heads/release/**"
  echo "                 + refs/heads/hotfix/** + refs/heads/develop"
  echo "    Enforcement:  active"
  echo "    Rules:"
  echo "      • Require signed commits .............. YES"
  echo "      • Require pull request ................ YES (1+ approvals)"
  echo "      • Require status checks ............... YES"
  echo "      • Block force pushes .................. YES"
  echo "      • Block deletions ..................... YES"
  echo "    Purpose: protect integration/release branches from"
  echo "    accidental force-push, deletion, or unreviewed changes."
  echo ""
  echo -e "  ${BOLD}Key: what NOT to protect${RESET}"
  echo "    Do NOT include these patterns in deletion-blocking rulesets:"
  echo "      • feature/*    • bugfix/*     • chore/*"
  echo "      • fix/*        • deps/*       • dependabot/*"
  echo "      • bumper/*     • renovate/*   • snyk-*"
  echo ""
  echo -e "  ${BOLD}Repo setting:${RESET}"
  local auto_delete
  auto_delete=$(echo "$REPO_SETTINGS_JSON" | jq -r '.delete_branch_on_merge // false')
  if [[ "$auto_delete" == "true" ]]; then
    echo -e "    Auto-delete head branches: ${GREEN}enabled ✔${RESET}"
  else
    echo -e "    Auto-delete head branches: ${RED}disabled ✖${RESET}"
    echo "    → Enable in Settings → General → 'Automatically delete head branches'"
  fi
  echo ""

  # Summary
  echo -e "${BOLD}================================================================${RESET}"
  echo -e "  ${BOLD}SUMMARY${RESET}"
  echo -e "    Merged PR branches to delete:   ${GREEN}${merged_count}${RESET}"
  echo -e "    Closed-unmerged to delete:       ${YELLOW}${closed_count}${RESET}"
  echo -e "    Open stale PRs to close:         ${CYAN}${stale_count}${RESET}"
  echo -e "    Orphan branches to delete:       ${RED}${orphan_count}${RESET}"
  echo -e "    Protection warnings:             ${YELLOW}${warn_count}${RESET}"
  echo -e "    ${BOLD}Total actionable items:          ${total}${RESET}"
  if ! $DELETE_MODE; then
    echo ""
    echo -e "  Run with ${BOLD}--delete${RESET} to execute cleanup actions."
  fi
  echo -e "${BOLD}================================================================${RESET}"
  echo ""
}

# ---------------------------------------------------------------------------
# Execute cleanup actions per bucket
# ---------------------------------------------------------------------------
delete_branch() {
  local branch_name="$1"
  local is_protected="${2:-false}"
  local encoded_branch
  encoded_branch=$(echo "$branch_name" | sed 's|/|%2F|g')

  # Always attempt deletion via API. The protected flag (from GitHub) only means
  # "some ruleset matches this branch" — it does NOT mean deletion is blocked.
  # Deletion is only blocked if a matching ruleset contains a 'deletion' rule.
  # Let the API decide; report the actual result.
  local api_output
  api_output=$(gh api -X DELETE "/repos/${REPO}/git/refs/heads/${encoded_branch}" 2>&1)
  local exit_code=$?

  if [[ $exit_code -eq 0 ]]; then
    log_ok "Deleted branch: ${branch_name}"
    ((DELETED_BRANCHES++)) || true
    return 0
  else
    if echo "$api_output" | grep -qi "protected"; then
      log_error "Cannot delete branch: ${branch_name} (blocked by deletion protection rule)"
      ((BLOCKED_PROTECTED++)) || true
    else
      log_error "Failed to delete branch: ${branch_name} — ${api_output}"
    fi
    ((ERRORS++)) || true
    return 1
  fi
}

execute_cleanup() {
  local merged_count closed_count stale_count orphan_count
  merged_count=$(jq 'length' "$BUCKET_MERGED")
  closed_count=$(jq 'length' "$BUCKET_CLOSED")
  stale_count=$(jq 'length' "$BUCKET_STALE_OPEN")
  orphan_count=$(jq 'length' "$BUCKET_ORPHAN")

  if [[ $((merged_count + closed_count + stale_count + orphan_count)) -eq 0 ]]; then
    log_info "Nothing to clean up."
    return
  fi

  echo -e "${BOLD}${RED}⚠  EXECUTING CLEANUP${RESET}"
  echo ""

  # Bucket 1: Delete merged PR branches
  if [[ "$merged_count" -gt 0 ]]; then
    log_info "Bucket 1: Deleting ${merged_count} merged PR branches..."
    local branch_name
    while IFS= read -r branch_name; do
      delete_branch "$branch_name"
    done < <(jq -r '.[].name' "$BUCKET_MERGED")
  fi

  # Bucket 2: Delete closed-unmerged PR branches
  if [[ "$closed_count" -gt 0 ]]; then
    echo ""
    log_info "Bucket 2: Deleting ${closed_count} closed-unmerged PR branches..."
    local branch_name
    while IFS= read -r branch_name; do
      delete_branch "$branch_name"
    done < <(jq -r '.[].name' "$BUCKET_CLOSED")
  fi

  # Bucket 3: Close stale open PRs (NEVER delete branch)
  if [[ "$stale_count" -gt 0 ]]; then
    echo ""
    log_info "Bucket 3: Closing ${stale_count} stale open PRs (branches preserved)..."
    local pr_number days_stale
    while IFS=$'\t' read -r pr_number days_stale; do
      if gh pr close "$pr_number" --repo "$REPO" \
          --comment "Automatically closed: no activity for ${days_stale} days. Reopen if this work is still needed." \
          &>/dev/null; then
        log_ok "Closed PR #${pr_number} (branch preserved)"
        ((CLOSED_PRS++)) || true
      else
        log_error "Failed to close PR #${pr_number}"
        ((ERRORS++)) || true
      fi
    done < <(jq -r '.[] | [(.number | tostring), (.days_stale | tostring)] | @tsv' "$BUCKET_STALE_OPEN")
  fi

  # Bucket 4: Delete orphan branches
  if [[ "$orphan_count" -gt 0 ]]; then
    echo ""
    log_info "Bucket 4: Deleting ${orphan_count} orphan branches..."
    local branch_name
    while IFS= read -r branch_name; do
      delete_branch "$branch_name"
    done < <(jq -r '.[].name' "$BUCKET_ORPHAN")
  fi

  # Final summary
  echo ""
  echo -e "${BOLD}--- CLEANUP RESULTS ---${RESET}"
  [[ $DELETED_BRANCHES -gt 0 ]] && log_ok "${DELETED_BRANCHES} branches deleted"
  [[ $CLOSED_PRS -gt 0 ]] && log_ok "${CLOSED_PRS} PRs closed (branches preserved)"
  [[ $BLOCKED_PROTECTED -gt 0 ]] && log_warn "${BLOCKED_PROTECTED} branches blocked by deletion protection rules"
  [[ $ERRORS -gt 0 ]] && log_error "${ERRORS} errors occurred"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  parse_args "$@"
  check_prerequisites
  init_temp_files

  fetch_repo_data
  classify_branches
  analyze_protections
  print_report

  if $DELETE_MODE; then
    execute_cleanup
  fi
}

main "$@"
