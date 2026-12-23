#!/usr/bin/env node
// Checks that a squash commit's message is what the forge builds. The forge serves the wrapper
// (the merge box and `forge-merge` run the same file), so importing it here means a change to the
// wrapper changes this check with it instead of a copy drifting.
//
//   PR_TITLE=... PR_NUMBER=N node scripts/forge-commit-message.mjs title
//   node scripts/forge-commit-message.mjs commits <before> <after>
//   node --test scripts/forge-commit-message.test.mjs
//
// `title` fails when the subject is over the wrapper's width. `commits` fails when a commit in
// before..after is not the message its pull request's title and description build. Exit 1 is a
// failed check and exit 2 a check that could not run, so a red run says which.
//
// FORGEJO_TOKEN is required for the API: this forge refuses anonymous calls even on a public repository.
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'

const ZEROS = /^0+$/

const dir = mkdtempSync(join(tmpdir(), 'forge-commit-message-'))
process.on('exit', () => rmSync(dir, { recursive: true, force: true }))

// A runner sets FORGEJO_SERVER_URL and FORGEJO_REPOSITORY; FORGE_URL names the forge for a run by hand
// and for the tests. Neither has a default, because the token is sent to what they name: with one, a
// run on another forge would send its own token to the default.
function forgeUrl() {
  const { FORGE_URL, FORGEJO_SERVER_URL } = process.env
  const forge = FORGE_URL || FORGEJO_SERVER_URL
  if (!forge) {
    throw new Error('no forge to ask: set FORGE_URL to its address, or FORGEJO_SERVER_URL as a runner does')
  }
  return forge.replace(/\/+$/, '')
}

function repository() {
  const { FORGEJO_REPOSITORY } = process.env
  if (!FORGEJO_REPOSITORY) {
    throw new Error('no repository to ask about: set FORGEJO_REPOSITORY to its owner/name')
  }
  return FORGEJO_REPOSITORY
}

async function loadWrapper() {
  const res = await fetch(`${forgeUrl()}/assets/js/wrap-commit.js`)
  if (!res.ok) throw new Error(`wrapper download failed: HTTP ${res.status}`)
  const file = join(dir, 'wrap-commit.mjs')
  writeFileSync(file, await res.text())
  return import(pathToFileURL(file).href)
}

function git(...args) {
  return execFileSync('git', args, { encoding: 'utf8' })
}

// `git log --format=%B` appends a terminator newline of its own, so the raw object is the only
// place the message is exactly what the merge wrote.
function commitMessage(sha) {
  const raw = git('cat-file', 'commit', sha)
  return raw.slice(raw.indexOf('\n\n') + 2).replace(/\n$/, '')
}

async function fetchPull(number) {
  const token = process.env.FORGEJO_TOKEN
  if (!token) throw new Error('FORGEJO_TOKEN is not set')
  const repo = repository()
  const res = await fetch(`${forgeUrl()}/api/v1/repos/${repo}/pulls/${number}`, {
    headers: { Authorization: `token ${token}` },
  })
  if (!res.ok) throw new Error(`${repo} PR #${number}: HTTP ${res.status}`)
  return res.json()
}

function unifiedDiff(expected, actual) {
  const a = join(dir, 'expected')
  const b = join(dir, 'actual')
  writeFileSync(a, expected + '\n')
  writeFileSync(b, actual + '\n')
  return (
    spawnSync('diff', ['-u', '--label', 'expected', '--label', 'actual', a, b], {
      encoding: 'utf8',
    }).stdout ?? ''
  )
}

async function checkTitle() {
  const { PR_TITLE: title, PR_NUMBER: number } = process.env
  if (title === undefined || !number) throw new Error('PR_TITLE and PR_NUMBER are required')
  const { buildMessage, columns, WIDTH } = await loadWrapper()
  // Forgejo shows a draft pull request with `WIP:` in front, but a draft cannot be merged: the
  // prefix goes by a title edit first, so the subject that lands never has it. Measuring it would
  // fail a draft for columns the commit will not have.
  const stripped = title.replace(/^\s*(?:\[WIP\]|WIP:)\s*/i, '')
  const { subject, subjectTooLong } = buildMessage({ number, title: stripped, description: '' })
  if (subjectTooLong) {
    console.error(`subject is ${columns(subject)} columns, over ${WIDTH}: ${subject}`)
    return 1
  }
  console.log(`subject is ${columns(subject)} columns`)
  return 0
}

async function checkCommits(before, after) {
  if (!before || !after) throw new Error('usage: commits <before> <after>')
  // Below, a `before` this clone cannot find reads as a forced push and passes unread. A shallow
  // clone can lack it after an ordinary push, and outside a repository nothing is found at all, so
  // either could turn a run green without checking a commit.
  const shallow = spawnSync('git', ['rev-parse', '--is-shallow-repository'], { encoding: 'utf8' })
  if (shallow.status !== 0) {
    throw new Error(shallow.stderr?.trim() || shallow.error?.message || 'git rev-parse failed')
  }
  if (shallow.stdout.trim() === 'true') {
    throw new Error('shallow clone: before..after needs the full history')
  }
  const isAncestor =
    spawnSync('git', ['merge-base', '--is-ancestor', before, after]).status === 0
  if (ZEROS.test(before) || !isAncestor) {
    console.log('forced or initial push; skipped')
    return 0
  }
  const { buildMessage, columns, WIDTH } = await loadWrapper()
  let failed = 0
  for (const sha of git('rev-list', '--reverse', `${before}..${after}`).split('\n').filter(Boolean)) {
    const actual = commitMessage(sha)
    const subject = actual.split('\n', 1)[0]
    const number = /\(#(\d+)\)$/.exec(subject)?.[1]
    if (!number) {
      console.error(`no (#N): ${sha}`)
      failed++
      continue
    }
    const pull = await fetchPull(number)
    const { subject: rebuiltSubject, message: expected, subjectTooLong } = buildMessage({
      number,
      title: pull.title,
      description: pull.body ?? '',
    })
    if (subjectTooLong) {
      console.error(`${sha} (#${number}) subject is ${columns(rebuiltSubject)} columns, over ${WIDTH}`)
      failed++
    }
    if (actual !== expected) {
      console.error(`${sha} (#${number}) differs from the message its PR builds:`)
      console.error(unifiedDiff(expected, actual))
      failed++
    }
  }
  if (failed === 0) console.log('every commit matches its PR')
  return failed === 0 ? 0 : 1
}

const [mode, ...rest] = process.argv.slice(2)
try {
  if (mode === 'title') process.exitCode = await checkTitle()
  else if (mode === 'commits') process.exitCode = await checkCommits(...rest)
  else throw new Error('usage: forge-commit-message.mjs title | commits <before> <after>')
} catch (err) {
  console.error(err.message)
  process.exitCode = 2
}
