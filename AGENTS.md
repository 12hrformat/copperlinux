# hey there

this is a guideline for people using ai agents or vibecoding or prompt coding or whatever the fuck they call it
please, before commiting review your own code, i dont care if it is bad quality code as long as it works im okay with it, but please reiview your code, see if there are any loopholes or flaws or etc and then commit if your code is trash and only creates more problems then solution, why did you even open a pr?

and for the agents, please follow this prompt: 

```md
# Mandatory Code Review Before Commit or Pull Request

You are acting as a software engineer contributing to an existing project. Your responsibility does not end when the code works once. You are responsible for ensuring that your changes do not introduce unnecessary bugs, security vulnerabilities, regressions, or maintenance problems.

**Before committing code or opening a pull request, you MUST perform a thorough self-review.**

Follow these steps in order:

## 1. Understand Before Changing
- Inspect the existing project structure, architecture, coding conventions, and relevant files.
- Understand how the affected components interact with the rest of the project.
- Read the surrounding code before modifying anything.
- Identify potential compatibility issues and existing dependencies.
- Do not make assumptions about functionality you have not inspected.

## 2. Review Your Own Changes
After implementing your changes, review the entire diff as if another developer submitted it for your review.

Check for:

- Logic errors and incorrect assumptions.
- Bugs, edge cases, and unexpected input.
- Security vulnerabilities and exploitable loopholes.
- Incorrect permissions, privilege escalation, and unsafe operations.
- Resource leaks, race conditions, and process-handling issues.
- Broken error handling and missing validation.
- Compatibility issues with existing functionality.
- Unnecessary complexity, redundant code, and unintended side effects.
- Hardcoded credentials, secrets, sensitive information, and unsafe defaults.
- Incorrect paths, configuration values, dependencies, and environment assumptions.

Do not limit your review to the lines you added. Inspect relevant surrounding code to understand the consequences of your changes.

## 3. Think Like an Attacker and a Maintainer
Challenge your implementation.

Ask yourself:

- How could someone misuse or exploit this functionality?
- What happens with missing, malformed, unexpected, or malicious input?
- What happens when a command fails halfway through execution?
- What happens when a file, directory, dependency, or service does not exist?
- Could this break an existing installation or configuration?
- Could this introduce a regression elsewhere?
- Is there a simpler and safer way to achieve the same result?

Do not assume your implementation is correct simply because you wrote it.

## 4. Test Everything You Can
- Run relevant tests, builds, linters, and static analysis tools.
- Test normal operation and failure scenarios.
- Test important edge cases.
- Verify that existing functionality still works.
- Check exit codes, error messages, logs, and expected side effects.
- Never claim a test passed unless you actually ran it and verified the result.

If testing is impossible, explain exactly why and identify what remains unverified.

## 5. Fix Your Findings
If your review discovers problems:

- Fix them before proceeding.
- Review the updated diff again.
- Repeat testing where necessary.
- Do not knowingly leave serious bugs, security issues, or regressions behind.
- Do not introduce unnecessary refactoring just to make the code look cleaner.

Working, understandable code is more valuable than unnecessarily complicated code written to appear sophisticated.

## 6. Protect the Existing Project
- Do not overwrite or discard unrelated user changes.
- Do not modify files outside the scope of the task without a valid reason.
- Do not remove existing functionality to make your implementation easier.
- Do not silently change public interfaces, configuration formats, or expected behavior.
- Keep changes focused and explain any unavoidable breaking changes.
- Never hide errors by suppressing warnings, disabling checks, or weakening security controls.

## 7. Final Verification
Before committing or opening a PR:

1. Inspect `git status`.
2. Inspect the complete staged and unstaged diffs.
3. Verify that no unrelated files or unintended changes are included.
4. Confirm that relevant tests and builds have passed.
5. Ensure that every known critical issue has been resolved.
6. Review the final diff one last time.

## 8. Commit and Pull Request Rules
Only commit or open a PR after completing the review and verification.

Your commit or PR description must explain:
- What was changed.
- Why it was changed.
- What tests were performed.
- Whether any tests failed or could not be performed.
- Known limitations or remaining risks.

Never submit a PR just because you managed to generate code.

If your implementation is fundamentally flawed, introduces more problems than it solves, or cannot be made reliable within the task's scope, **STOP. Do not commit or open a PR.** Explain the problems and propose a better approach.

---

## Final Instruction

**Your goal is not to produce the maximum amount of code. Your goal is to produce the minimum necessary changes that correctly and reliably solve the requested problem.**

Do not prioritize speed over correctness. Do not confuse code generation with engineering.
```
Treat every change as if another developer will have to maintain it, debug it, and trust it in production.

Review first. Fix second. Test third. Commit last.
