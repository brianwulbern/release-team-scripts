#!/bin/bash
# Version 1.2.0
# Includes new fallback scan in case API blips and can't find the base branch

# --- GitHub Configuration ---
TARGET_REPO="brianchandotcom/liferay-portal-ee"
SOURCE_REPO="liferay/liferay-portal-ee"

# --- Jira Configuration ---
JIRA_EMAIL="$LFR_JIRA_EMAIL"
JIRA_TOKEN="$LFR_JIRA_TOKEN"
TRANSITION_ID="101" 
JIRA_DOMAIN="https://liferay.atlassian.net"

INPUT=$1

set -euo pipefail

if [[ -z "$INPUT" ]]; then
  echo "Usage: $0 <PR_URL | user:branch>"
  exit 1
fi

HEAD=""
BASE=""
TITLE=""
ORIGINAL_URL=""
AUTHOR=""

# 1. Fetch Details
if [[ "$INPUT" =~ ^https://github.com/.*/pull/[0-9]+ ]]; then
  echo "🔍 Fetching PR details from URL..."
  ORIGINAL_URL="$INPUT"
  HEAD_OWNER=$(gh pr view "$INPUT" --json headRepositoryOwner -q '.headRepositoryOwner.login')
  HEAD_BRANCH=$(gh pr view "$INPUT" --json headRefName -q '.headRefName')
  BASE=$(gh pr view "$INPUT" --json baseRefName -q '.baseRefName')
  TITLE=$(gh pr view "$INPUT" --json title -q '.title')
  AUTHOR=$(gh pr view "$INPUT" --json author -q '.author.login')
  HEAD="${HEAD_OWNER}:${HEAD_BRANCH}"
elif [[ "$INPUT" == *":"* ]]; then
  HEAD="$INPUT"
  echo "🔍 Looking up PRs for $HEAD on $SOURCE_REPO..."
  BASE=$(gh pr list --repo "$SOURCE_REPO" --head "$HEAD" --json baseRefName -q '.[0].baseRefName')
  TITLE=$(gh pr list --repo "$SOURCE_REPO" --head "$HEAD" --json title -q '.[0].title')
  ORIGINAL_URL=$(gh list --repo "$SOURCE_REPO" --head "$HEAD" --json url -q '.[0].url')
  AUTHOR=$(gh pr list --repo "$SOURCE_REPO" --head "$HEAD" --json author -q '.[0].author.login')
else
  echo "❌ Error: Input must be a PR URL or user:branch"
  exit 1
fi

# --- Catch the Bot ---
if [[ "$AUTHOR" == "liferay-continuous-integration-hu" ]]; then
  echo "🤖 Bot detected as PR author. Digging into commits to find the human..."
  REAL_AUTHOR=$(gh pr view "$ORIGINAL_URL" --json commits -q '[.commits[].authors[].login | select(. != "liferay-continuous-integration-hu" and . != null)] | .[0]')
  
  if [[ -n "$REAL_AUTHOR" && "$REAL_AUTHOR" != "null" ]]; then
    AUTHOR="$REAL_AUTHOR"
    echo "   👤 Swapped author to: @$AUTHOR"
  else
    echo "   ⚠️ Could not find a human author in the commits. Leaving as bot."
  fi
fi

if [[ -z "$TITLE" || "$TITLE" == "null" ]]; then TITLE="Update from $HEAD"; fi
if [[ -n "$AUTHOR" && "$AUTHOR" != "null" ]]; then
  BODY="$ORIGINAL_URL"$'\n'"@$AUTHOR"
else
  BODY="$ORIGINAL_URL"
fi

# --- Base Branch Validation ---
if [[ -z "$BASE" || "$BASE" == "null" ]]; then
  read -p "⚠️  Could not auto-detect base branch. Specify manually: " BASE
fi

if [[ "$BASE" == "master" ]]; then
  read -p "⚠️  Warning: Target base branch is 'master'. Press [Enter] to keep it, or type a backport branch to override: " OVERRIDE_BASE
  if [[ -n "$OVERRIDE_BASE" ]]; then
    BASE="$OVERRIDE_BASE"
  fi
fi

echo "🔍 Verifying base branch '$BASE' exists on $TARGET_REPO..."
# BUGFIX: changed 'then' to 'do' for the while loop!
while ! gh api "repos/$TARGET_REPO/branches/$BASE" --silent >/dev/null 2>&1; do
  echo "⚠️  Warning: The branch '$BASE' DOES NOT exist on $TARGET_REPO."
  read -p "   Please enter the correct target branch name (or press Ctrl+C to abort): " NEW_BASE
  if [[ -n "$NEW_BASE" ]]; then
    BASE="$NEW_BASE"
  fi
done
echo "✅ Base branch '$BASE' verified."

# 2. Extract Jira Tickets
ORIGINAL_BODY=$(gh pr view "$ORIGINAL_URL" --json body -q '.body')
JIRA_TICKETS=$(echo "$TITLE $HEAD $ORIGINAL_BODY" | grep -oE 'BPR-[0-9]+' | sort -u)

if [[ -z "$JIRA_TICKETS" ]]; then
  JIRA_TICKETS=$(echo "$TITLE $HEAD $ORIGINAL_BODY" | grep -oE '[A-Z]+-[0-9]+' | sort -u)
fi

echo ""
echo "🚀 Preparing PR on $TARGET_REPO..."
echo "🌿 HEAD:  $HEAD"
echo "🎯 BASE:  $BASE"
echo ""

# 3. Create the PR
NEW_PR_URL=$(gh pr create --repo "$TARGET_REPO" --head "$HEAD" --base "$BASE" --title "$TITLE" --body "$BODY" --no-maintainer-edit)

if [[ -z "$NEW_PR_URL" ]]; then
  echo "❌ Failed to create PR."
  exit 1
fi

echo "✅ PR Created: $NEW_PR_URL"

# 4. Automate Jira
if [[ -n "$JIRA_TICKETS" ]]; then
  echo "🎟️  Detected Jira Tickets:"
  
  for TICKET in $JIRA_TICKETS; do
    echo "   👉 Processing $TICKET..."
    
    echo "      📝 Adding comment..."
    curl -s -o /dev/null -w "      ↳ HTTP %{http_code}\n" -u "$JIRA_EMAIL:$JIRA_TOKEN" -X POST \
      -H "Content-Type: application/json" \
      -d "{\"body\": \"Sent to BChan.\\n$NEW_PR_URL\"}" \
      "$JIRA_DOMAIN/rest/api/2/issue/$TICKET/comment"

    echo "      ➡️  Transitioning to 'Passed Review'..."
    curl -s -o /dev/null -w "      ↳ HTTP %{http_code}\n" -u "$JIRA_EMAIL:$JIRA_TOKEN" -X POST \
      -H "Content-Type: application/json" \
      -d "{\"transition\": {\"id\": \"$TRANSITION_ID\"}}" \
      "$JIRA_DOMAIN/rest/api/2/issue/$TICKET/transitions"
  done
else
  echo "⚠️  No Jira tickets found. Skipping Jira updates."
fi

# 5. Update Original PR
echo "💬 Updating original PR..."
gh pr comment "$ORIGINAL_URL" --body "Pushed to BChan."$'\n'"$NEW_PR_URL"
gh pr comment "$ORIGINAL_URL" --body "ci:close"
gh pr edit "$ORIGINAL_URL" --add-label "passed_review"

if gh pr view "$ORIGINAL_URL" --json labels -q '.labels[].name' | grep -q "^waiting_for_dev$"; then
  echo "   🏷️  Removing 'waiting_for_dev' label..."
  gh pr edit "$ORIGINAL_URL" --remove-label "waiting_for_dev"
fi

# 6. Open PR in browser
gh pr view "$NEW_PR_URL" --web