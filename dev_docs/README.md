# Contributor notes

These stay out of the Hex package and HexDocs.

| What | Where |
|---|---|
| Decisions and why they were taken | `plans/{YYYY-MM-DD}-{topic}.md` |
| Review of one pull request | `pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
| Review of a release | `release_reviews/{version}/{AGENT}_REVIEW.md` |
| Any other review | `reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

The rules are in [AGENTS.md](../AGENTS.md), "Review files".

A review has the scope, the date, the reviewer and the commit it read; a verdict;
the findings, worst first, each with its file, what goes wrong and how, and the fix
or the reason it was left; and what was checked and holds, so the next reviewer
need not repeat it.
