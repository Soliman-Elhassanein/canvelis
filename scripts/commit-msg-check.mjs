import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const AI_COAUTHOR_RE =
  /^\s*co-authored-by\s*:.*(?:^|[^a-z])(?:claude|codex|gemini|gpt|chatgpt|copilot|glm|kimi|anthropic|openai)(?:[^a-z]|$)/i;
const GENERATED_WITH_RE = /\bgenerated\s+with\b/i;
const ROBOT_EMOJI_RE = /\u{1F916}/u;

function stripGitComments(message) {
  const lines = message.replace(/\r\n/g, '\n').split('\n');
  const kept = [];
  for (const line of lines) {
    if (line.startsWith('# ------------------------ >8 ------------------------')) break;
    if (line.startsWith('#')) continue;
    kept.push(line);
  }
  return kept;
}

/** Validate a git commit message against AI attribution rules. */
export function checkCommitMessage(message) {
  const violations = [];
  for (const line of stripGitComments(message)) {
    if (AI_COAUTHOR_RE.test(line)) {
      violations.push(`Forbidden AI Co-Authored-By line: "${line.trim()}"`);
    }
    if (GENERATED_WITH_RE.test(line)) {
      violations.push(`Forbidden "Generated with" attribution line: "${line.trim()}"`);
    }
    if (ROBOT_EMOJI_RE.test(line)) {
      violations.push(`Forbidden robot emoji in commit message: "${line.trim()}"`);
    }
  }
  return { ok: violations.length === 0, violations };
}

function isMainModule(metaUrl) {
  if (!process.argv[1]) return false;
  const self = path.resolve(fileURLToPath(metaUrl));
  const entry = path.resolve(process.argv[1]);
  return process.platform === 'win32'
    ? self.toLowerCase() === entry.toLowerCase()
    : self === entry;
}

if (isMainModule(import.meta.url)) {
  const filePath = process.argv[2];
  if (!filePath) {
    console.error('Usage: node scripts/commit-msg-check.mjs <commit-msg-file>');
    process.exitCode = 1;
  } else {
    try {
      const content = fs.readFileSync(filePath, 'utf8');
      const result = checkCommitMessage(content);
      if (!result.ok) {
        console.error('Refusing commit message:');
        for (const violation of result.violations) {
          console.error(`  - ${violation}`);
        }
        console.error(
          'Rule: Commit messages must describe the change only, with no AI Co-Authored-By lines, "Generated with" footers, or robot emoji.',
        );
        console.error(
          'Fix: Remove the attribution line or emoji and re-run git commit with a concise imperative message.',
        );
        process.exitCode = 1;
      }
    } catch (error) {
      console.error(`commit-msg-check: failed to read ${filePath}: ${error.message}`);
      process.exitCode = 1;
    }
  }
}
