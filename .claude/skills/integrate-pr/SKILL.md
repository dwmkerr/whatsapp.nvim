---
name: integrate-pr
description: Take a contributor's pull request the rest of the way while keeping them as the author on main. Merges their pull request into an integration branch, adds the maintainer's fixes and before/after recordings there, and opens one pull request to main that is merged with a merge commit. Use when the user says "integrate pr #N", "take over #N but keep their credit", or a contributor's pull request needs fixes, a rebase or evidence before it can land.
---

# Integrate a contributor's pull request

The repository squash-merges ordinary pull requests. A squash of someone else's work under the maintainer's name drops them to a `Co-authored-by:` line, and GitHub's contributor graph and the contrib.rocks wall in the README count only commit authors. This flow keeps the contributor's commit, with their name on it, all the way to `main`:

```
main ──●──────────────────────────────●  merge commit (maintainer merges)
        \                            /
         ●  integrate/pr-N           ●── maintainer fixes, evidence
          \  (from the PR's base)   /
           ●── contributor's PR, squash-merged here (their author)
```

It works whether or not the pull request allows maintainer edits, because changing a pull request's base branch is always allowed.

Running this skill is the maintainer's go-ahead to create the integration branch, retarget and merge the contributor's pull request into it, push fixes there and open the pull request to `main`. Never push to `main` and never force-push. Merge the integration pull request into `main` only when the maintainer says so, and only as in step 7. Follow `AGENTS.md` throughout, including the rules on personal data (evidence comes only from the synthetic account).

## 1. Read the pull request

```bash
N=82
gh pr view $N --repo dwmkerr/whatsapp.nvim --json number,title,author,body,headRefName,headRepositoryOwner,baseRefName,mergeable,maintainerCanModify
gh pr diff $N --repo dwmkerr/whatsapp.nvim
```

Review it as you would any change: does it follow `AGENTS.md` (comments explain why, the plugin mirrors the phone, focus never decides whether a key exists)? Is anything remote-controlled (names, message text) inserted unsafely? Do the tests fail without the change? Write the findings down; they become the fixes in step 4 and the review notes in step 6.

Stop and tell the maintainer instead when the pull request needs a design decision (a new key, a layout change, something the plugin sends to WhatsApp) that no issue or discussion has settled.

## 2. Create the integration branch at the pull request's base

The branch starts where the contributor started, so their pull request merges into it without conflicts. Conflicts with today's `main` are resolved later, on the integration branch.

```bash
git fetch origin main "pull/$N/head:pr-$N"
BASE=$(git merge-base origin/main pr-$N)
# Braces matter: in zsh "$BASE:r..." reads :r as a modifier.
git push origin "${BASE}:refs/heads/integrate/pr-${N}"
```

When the pull request is stacked on another of the contributor's open pull requests, the merge-base is too early: the squash in step 3 would then carry both changes. Start at the commit just before this pull request's own commits instead, which is the head of the pull request below it:

```bash
gh pr view $N --repo dwmkerr/whatsapp.nvim --json commits --jq '.commits[].oid'   # oldest first
BASE=$(git rev-parse <first commit of this pull request>^)
```

In zsh an unquoted variable holding several file names is one argument, not several. Pass file lists through `xargs` (`git diff --name-only --diff-filter=U | xargs git checkout origin/main --`).

## 3. Merge the contributor's pull request into it

```bash
gh pr edit $N --repo dwmkerr/whatsapp.nvim --base integrate/pr-$N
gh pr merge $N --repo dwmkerr/whatsapp.nvim --squash
```

The squash commit takes the pull request's title; if that title is not a conventional commit, pass `--subject "<type>: <title> (#$N)"`. Check the author afterwards:

```bash
git fetch origin && git log -1 --format='%an <%ae>' origin/integrate/pr-$N
```

It must be the contributor. Then thank them on their pull request, saying what happens next, for example:

> Thanks @login! I've merged this into `integrate/pr-N`, where I'll resolve the conflict with `main` and add a couple of small fixes. It lands on `main` through #M with your commit and authorship kept.

Post the comment after step 6, when #M exists.

## 4. Bring in main and fix

```bash
git switch -c integrate/pr-$N origin/integrate/pr-$N
git merge origin/main      # resolve conflicts, then commit
```

The merge commit message is conventional: `chore: merge main into integrate/pr-N`. Make each fix from step 1 its own commit with a conventional message. Run `make test` and check the exit code.

## 5. Record before and after

When the change is visible, follow steps 3 to 6 of the `resolve-issue` skill: reproduce it in the synthetic account (`dist/test/fixtures/synthetic.json`), record "before" from `origin/main` (in a worktree) and "after" from the integration branch with the same script, and upload only the before/after files to the `pr-assets` branch under `pr-$N/`. Bridge or Lua logic with nothing to see needs a test that fails on `main` instead.

## 6. Open the pull request to main

```bash
git push -u origin integrate/pr-$N
gh pr create --repo dwmkerr/whatsapp.nvim --base main --head integrate/pr-$N \
  --title "<the contributor's conventional title>" --body-file scratch/integrate-$N/pr.md
```

The merge commit on `main` takes this pull request's title and body, so the title is the contributor's change, not "integrate". The body:

````markdown
## Summary
- Integrates #N by @login: <what their change does>.
- On top: <each fix, one line>.

**Merge with a merge commit, not squash**, so @login's commit keeps its author on `main`.

## Before and after
<table from resolve-issue, when there is something to see>

## Checks
- `make test`: <result>
- <conflicts resolved, and how>
````

Then post the thank-you comment from step 3 on the contributor's pull request, linking this one.

## 7. Report, then merge with a merge commit

Give the maintainer the integration pull request URL, what you fixed, and anything unchecked, and offer to merge it. A squash here loses the contributor's authorship for good, and GitHub's merge button remembers the last method used, so the button is the risky path.

When the maintainer says to merge, do it from the command line so the method is explicit:

```bash
gh pr merge $M --repo dwmkerr/whatsapp.nvim --merge
git fetch origin
git merge-base --is-ancestor <contributor's commit> origin/main && echo "credited"
git log -1 --format='%p' origin/main | wc -w    # 2 parents: a merge commit
```

If the maintainer merges with the button instead, check the same way afterwards. If it was squashed, the contributor's commit still exists on `integrate/pr-N`; bring it into `main`'s history without changing any file, and merge that pull request with `--merge`:

```bash
git switch -c chore/credit-pr-$N origin/main
git merge -s ours --no-ff origin/integrate/pr-$N -m "chore: credit @login for #N"
git diff origin/main --stat    # must be empty
```

GitHub's contributor list and the contrib.rocks wall pick the commit up within a day.
