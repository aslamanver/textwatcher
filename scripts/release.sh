#!/bin/bash
# Publish TextWatcher on GitHub and Homebrew. Only code that passed the test on GitHub.
# build.sh builds the app and holds VERSION.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/build.sh"

REPO="aslamanver/textwatcher"  # GitHub owner/name
TAP_DIR="$PROJECT_DIR/../homebrew-tap"  # The Homebrew repository, next to this one

# Files that the build does not use. Changes to them need no new tests.
# Keep this the same as paths-ignore in .github/workflows/release.yml.
DOCS=(README.md LICENSE index.html site icon/AppIcon.png icon/demo.svg .github/FUNDING.yml)

usage() {
    cat <<'EOF_USAGE'
Usage: ./scripts/release.sh [action]

  --tag         Tag this version and push the tag. GitHub then releases it.
                Waits for the tests on GitHub, and stops if they failed.
  --release     Build, package and publish this version on GitHub.
                Needs passed tests too.
  --homebrew    Update Homebrew to this version, after --release
  --help        Show this help

Raise VERSION in scripts/build.sh before each release.
EOF_USAGE
}

# A release must match the code that people see on GitHub.
check_pushed() {
    local HEAD MAIN
    HEAD="$(git -C "$PROJECT_DIR" rev-parse --verify -q HEAD || true)"
    MAIN="$(git -C "$PROJECT_DIR" ls-remote origin refs/heads/main | cut -f1)"
    [[ -n "$HEAD" && "$HEAD" == "$MAIN" && -z "$(git -C "$PROJECT_DIR" status --porcelain)" ]] || {
        echo "Commit your changes and push them to main first." >&2
        exit 1
    }
}

check_github() {
    command -v gh >/dev/null || {
        echo "Install the GitHub command first: brew install gh" >&2
        exit 1
    }

    gh auth status >/dev/null 2>&1 || {
        echo "Sign in to GitHub first: gh auth login" >&2
        exit 1
    }
}

# Prints "status url conclusion" of the newest test run for the same code as commit $1.
# Only DOCS may differ. Runs for pull requests and tags do not count: a pull request
# tests other code, and a release must not wait for itself.
find_tests() {
    local RUNS SHA RESULT
    RUNS="$(gh run list --repo "$REPO" --workflow release.yml --branch main --event push --limit 50 \
        --json headSha,status,url,conclusion --jq '.[] | "\(.headSha) \(.status) \(.url) \(.conclusion)"')" || return 1

    while read -r SHA RESULT; do
        [[ -n "$SHA" ]] || continue
        if git -C "$PROJECT_DIR" diff --quiet "$SHA" "$1" -- . "${DOCS[@]/#/:!}" 2>/dev/null; then
            echo "$RESULT"
            return 0
        fi
    done <<< "$RUNS"
}

# A release must be code that passed the test in .github/workflows/release.yml on main.
# Waits while it runs.
check_tests() {
    local HEAD FOUND STATUS URL CONCLUSION WAITING="" MISSING=0
    HEAD="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

    while true; do
        FOUND="$(find_tests "$HEAD")" || {
            echo "Cannot read the tests on GitHub. Nothing was released." >&2
            exit 1
        }
        read -r STATUS URL CONCLUSION <<< "$FOUND" || true
        [[ "$STATUS" != completed ]] || break

        if [[ -z "$STATUS" ]]; then
            # GitHub needs a moment after a push to list the new run.
            [[ $((MISSING += 1)) -le 6 ]] || {
                echo "No tests on GitHub for this code. Nothing was released." >&2
                echo "See https://github.com/$REPO/actions/workflows/release.yml" >&2
                exit 1
            }
            [[ $MISSING -gt 1 ]] || echo "Looking for the tests on GitHub..."
        elif [[ -z "$WAITING" ]]; then
            echo "Waiting for the tests on GitHub (Ctrl+C to stop): $URL"
            WAITING=yes
        else
            echo "Still waiting..."
        fi
        sleep 10
    done

    [[ "$CONCLUSION" == success ]] || {
        echo "The tests on GitHub did not pass ($CONCLUSION). Nothing was released." >&2
        echo "$URL" >&2
        exit 1
    }

    # The code may have changed during the wait.
    check_pushed
    [[ "$(git -C "$PROJECT_DIR" rev-parse HEAD)" == "$HEAD" ]] || {
        echo "There is a new commit since the tests were checked. Run this again." >&2
        exit 1
    }
    echo "Tests passed: $URL"
}

# Starts the release in .github/workflows/release.yml, which builds and publishes the release.
tag() {
    local TAG="v$VERSION" FOUND

    check_github

    FOUND="$(git -C "$PROJECT_DIR" ls-remote origin "refs/tags/$TAG")"
    [[ -z "$FOUND" ]] || {
        echo "$TAG is already on GitHub. Raise VERSION in scripts/build.sh, then commit and push." >&2
        exit 1
    }
    check_pushed
    check_tests

    # A tag that is only on this Mac is left from a push that failed.
    if git -C "$PROJECT_DIR" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
        [[ "$(git -C "$PROJECT_DIR" rev-parse "$TAG^{commit}")" == "$(git -C "$PROJECT_DIR" rev-parse HEAD)" ]] || {
            echo "$TAG exists on this Mac for an older commit. Remove it first: git tag -d $TAG" >&2
            exit 1
        }
    else
        git -C "$PROJECT_DIR" tag -m "$TAG" "$TAG"
    fi

    git -C "$PROJECT_DIR" push --quiet origin "refs/tags/$TAG"
    echo "$TAG is on GitHub. The release is ready in a few minutes:"
    echo "https://github.com/$REPO/actions"
}

# Also run by .github/workflows/release.yml. Everything is checked before building.
release() {
    local TAG="v$VERSION" HEAD

    check_github

    choose_certificate
    [[ "$SIGN_IDENTITY" != "-" ]] || {
        echo "A release needs a certificate. Without one, macOS asks for permission after each update." >&2
        exit 1
    }

    check_pushed
    HEAD="$(git -C "$PROJECT_DIR" rev-parse HEAD)"

    if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
        echo "$TAG is already released. Raise VERSION in scripts/build.sh, then commit and push." >&2
        exit 1
    fi
    check_tests

    build
    package
    gh release create "$TAG" "$ZIP" --repo "$REPO" --target "$HEAD" \
        --title "TextWatcher $VERSION" --generate-notes
}

# The release workflow does the same on GitHub when it has the TAP_KEY secret.
homebrew() {
    local CASK="Casks/textwatcher.rb" SHA

    [[ -f "$TAP_DIR/$CASK" ]] || {
        echo "Missing $CASK in $TAP_DIR" >&2
        exit 1
    }
    cd "$TAP_DIR"

    [[ -z "$(git status --porcelain)" ]] || {
        echo "Commit or undo your own changes in homebrew-tap first." >&2
        exit 1
    }
    git pull --quiet --ff-only

    # From the release, not from build/: people download that one.
    SHA="$(curl -fsSL "https://github.com/$REPO/releases/download/v$VERSION/TextWatcher.zip" | shasum -a 256 | cut -d' ' -f1)" || {
        echo "v$VERSION is not released yet. Run ./scripts/release.sh --release first." >&2
        exit 1
    }

    sed -i '' -e "s/^  version \".*\"/  version \"$VERSION\"/" -e "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" "$CASK"
    if git diff --quiet; then
        echo "Homebrew already has $VERSION."
        return
    fi
    git --no-pager diff --unified=0 "$CASK"
    git commit --quiet -m "TextWatcher $VERSION" "$CASK"
    git push --quiet
    echo "Homebrew now has $VERSION."
}

[[ $# -le 1 ]] || {
    echo "Use one action at a time." >&2
    usage >&2
    exit 1
}

case "${1:-}" in
    --tag)       tag ;;
    --release)   release ;;
    --homebrew)  homebrew ;;
    ""|--help)   usage ;;
    *)
        echo "Unknown action: $1" >&2
        usage >&2
        exit 1
        ;;
esac
